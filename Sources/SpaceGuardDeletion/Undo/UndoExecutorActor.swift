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

/// 基于 `FileManager.default.moveItem` 的默认不覆盖还原适配器。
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

/// 冲突安全不覆盖撤销执行器。
///
/// 在还原前强制执行操作终态核验、`HardcodedDenylist` 双路径护栏、基于 POSIX `lstat` 的目标路径
/// 严格无冲突验证（明确要求 `ENOENT`，拒绝悬空符号链接及 `EACCES`/`EPERM` 不可观测路径），
/// 并在还原成功后落盘更新账本审计状态（保留 `trashPath`）。
public actor UndoExecutorActor {
    private var ledger: FeatureLedger?
    private let restoreAdapter: any UndoRestoreAdapting
    private let denylist: HardcodedDenylist

    /// 创建撤销执行器实例。
    /// - Parameters:
    ///   - databaseURL: `FeatureLedger` 持久化 SQLite 数据库文件路径。
    ///   - restoreAdapter: 不覆盖还原适配器（默认使用 `SystemFileManagerUndoRestoreAdapter`）。
    ///   - denylist: 硬编码 Denylist 护栏实例。
    public init(
        databaseURL: URL,
        restoreAdapter: any UndoRestoreAdapting = SystemFileManagerUndoRestoreAdapter(),
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws {
        self.ledger = try FeatureLedger(databaseURL: databaseURL)
        self.restoreAdapter = restoreAdapter
        self.denylist = denylist
    }

    /// 关闭底层账本数据库连接。
    public func close() async throws {
        guard let activeLedger = ledger else { return }
        ledger = nil
        try await activeLedger.close()
    }

    /// 从废纸篓安全还原指定事务中的单个已删除条目（目标位置存在任何冲突或不可访问时 Fail-Closed 拒绝）。
    /// - Parameters:
    ///   - operationID: 删除事务唯一 ID。
    ///   - itemID: 待还原的清单条目 ID。
    /// - Returns: 还原落盘后的条目状态快照（`status == .restored`，保留 `trashPath` 审计证据）。
    public func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
        let activeLedger = try requireLedger()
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

        // 1. 校验原路径与废纸篓路径均不命中硬编码 Denylist
        try denylist.validateDeletable(path: originalPath, isDirectory: isDirectory)
        try denylist.validateDeletable(path: trashPath, isDirectory: isDirectory)

        // 2. 使用 POSIX lstat 执行不跟随符号链接的严格冲突检查（严禁使用 fileExists）
        try ensureDestinationAbsentNoFollow(originalPath: originalPath, trashPath: trashPath)

        // 3. 确认废纸篓源文件本身可信存在（同样不跟随符号链接）
        try ensureTrashSourceExistsNoFollow(trashPath: trashPath)

        // 4. 执行不覆盖移动还原并持久化审计状态（保留 trashPath）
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

    /// 仅当 `lstat(originalPath)` 明确返回 `-1` 且 `errno == ENOENT` 时放行；
    /// 已有普通文件、目录、悬空符号链接或父目录 `EACCES`/`EPERM` 不可访问时，一律 Fail-Closed 抛出 `restoreConflict`。
    private func ensureDestinationAbsentNoFollow(originalPath: String, trashPath: String) throws {
        var destStat = stat()
        errno = 0
        let status = lstat(originalPath, &destStat)
        if status == 0 {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
        let err = errno
        guard err == ENOENT else {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
    }

    private func ensureTrashSourceExistsNoFollow(trashPath: String) throws {
        var trashStat = stat()
        errno = 0
        guard lstat(trashPath, &trashStat) == 0 else {
            let err = errno
            if err == EACCES || err == EPERM {
                throw SpaceGuardError.permissionDenied(path: trashPath, errnoCode: err)
            }
            throw SpaceGuardError.systemCallFailed(operation: "lstat", path: trashPath, errnoCode: err)
        }
    }
}
