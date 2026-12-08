import Darwin
import Foundation
import SpaceGuardCore

/// 非提权废纸篓适配器协议。
///
/// 实现者必须仅将已核验的目标移入废纸篓或安全隔离区，**严禁**执行永久删除（`removeItem`/`unlink`）、
/// 自动清空废纸篓、申请提权或绕过 TCC 权限门禁。
public protocol TrashAdapting: Sendable {
    /// 将已通过执行前核验的目标移入废纸篓，并返回落盘后的废纸篓目标路径。
    /// - Parameter verifiedPath: 经过执行前复核与 Denylist 校验的绝对路径。
    /// - Returns: 移入废纸篓后的目标绝对路径。
    func moveToTrash(at verifiedPath: String) throws -> String
}

/// 阶段稿默认启用的显式停用废纸篓适配器。
///
/// 在完成真实对象绑定与 MBP 实机验证前，默认拒绝执行任何真实磁盘废纸篓移动操作，防止阶段稿误触真实文件系统。
public struct DisabledTrashAdapter: TrashAdapting, Sendable {
    /// 创建默认停用的废纸篓适配器。
    public init() {}

    public func moveToTrash(at verifiedPath: String) throws -> String {
        throw SpaceGuardError.systemCallFailed(
            operation: "trashItem(disabled)",
            path: verifiedPath,
            errnoCode: ENOTSUP
        )
    }
}

/// 基于系统 `FileManager.default.trashItem(at:resultingItemURL:)` 的非提权废纸篓适配器。
///
/// 仅限在完成显式实机绑定与用户确认后显式注入使用；阶段稿默认不启用。
public struct SystemFileManagerTrashAdapter: TrashAdapting, Sendable {
    /// 创建系统废纸篓适配器。
    public init() {}

    public func moveToTrash(at verifiedPath: String) throws -> String {
        let sourceURL = URL(fileURLWithPath: verifiedPath)
        var resultingURL: NSURL?
        do {
            try FileManager.default.trashItem(at: sourceURL, resultingItemURL: &resultingURL)
        } catch let error as SpaceGuardError {
            throw error
        } catch {
            throw mapFileManagerError(error, operation: "trashItem", path: verifiedPath)
        }

        guard let trashedPath = resultingURL?.path, !trashedPath.isEmpty else {
            throw SpaceGuardError.systemCallFailed(
                operation: "trashItem",
                path: verifiedPath,
                errnoCode: EIO
            )
        }
        return trashedPath
    }
}

/// 卷可用容量只读测量协议。
///
/// 仅用于观测删除前后卷可用空间的参考差值；若任意一侧不可测或系统查询失败，必须返回 `nil`，
/// 且观测差值**绝不能**直接作为账本中单次操作的 `actualFreedBytes`。
public protocol VolumeCapacityMeasuring: Sendable {
    /// 查询指定路径所在卷的当前可用字节数。
    /// - Parameter path: 目标文件或所在目录路径。
    /// - Returns: 当前卷可用字节数；不可测时返回 `nil`。
    func availableCapacityBytes(forPath path: String) -> Int64?
}

/// 基于 `URLResourceValues`（`volumeAvailableCapacityForImportantUsageKey` / `volumeAvailableCapacityKey`）的真实卷容量测量器。
public struct SystemVolumeCapacityMeasurer: VolumeCapacityMeasuring, Sendable {
    /// 创建系统卷容量测量器。
    public init() {}

    public func availableCapacityBytes(forPath path: String) -> Int64? {
        let candidateURL = existingAnchorURL(forPath: path)
        guard let values = try? candidateURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return nil
        }

        if let importantCapacity = values.volumeAvailableCapacityForImportantUsage, importantCapacity >= 0 {
            return importantCapacity
        }
        if let standardCapacity = values.volumeAvailableCapacity, standardCapacity >= 0 {
            return Int64(standardCapacity)
        }
        return nil
    }

    private func existingAnchorURL(forPath path: String) -> URL {
        var current = URL(fileURLWithPath: path)
        var statBuf = stat()
        while current.path != "/" {
            if lstat(current.path, &statBuf) == 0 {
                return current
            }
            current.deleteLastPathComponent()
        }
        return current
    }
}

/// 基于 POSIX `lstat`（不跟随符号链接）与 TN3150 防实体化策略的只读实时目标探针。
///
/// 全程在禁用线程级 `IOPOL_MATERIALIZE_DATALESS_FILES` 策略区间内执行只读元数据采样，
/// 绝不触发 iCloud 云占位文件下载，绝不打开或修改文件内容。
/// 若 `realpath` 解析失败，严格返回 `resolvedPath = nil`（绝不回退为原路径）。
public struct PosixReadOnlyTargetProbe: ReadOnlyTargetProbing, Sendable {
    /// 创建 POSIX 只读目标探针。
    public init() {}

    public func probe(item: OperationManifestItem) throws -> LiveTargetObservation? {
        try withMaterializationDisabled {
            var statBuf = stat()
            errno = 0
            guard lstat(item.canonicalPath, &statBuf) == 0 else {
                let err = errno
                if err == ENOENT || err == ENOTDIR {
                    return nil
                }
                if err == EACCES || err == EPERM {
                    throw SpaceGuardError.permissionDenied(path: item.canonicalPath, errnoCode: err)
                }
                throw SpaceGuardError.systemCallFailed(operation: "lstat", path: item.canonicalPath, errnoCode: err)
            }

            let fileType = mapPosixFileType(statBuf.st_mode)
            let volumeID = UInt64(UInt32(bitPattern: statBuf.st_dev))
            let fileID = UInt64(statBuf.st_ino)
            let logicalBytes = Int64(statBuf.st_size)
            let modifiedAt = dateFromTimespec(statBuf.st_mtimespec)
            let resolvedPath = realPathSync(item.canonicalPath)

            return LiveTargetObservation(
                resolvedPath: resolvedPath,
                observedIdentity: FileIdentity(volumeID: volumeID, fileID: fileID),
                observedFileType: fileType,
                observedLogicalBytes: logicalBytes,
                observedModifiedAt: modifiedAt
            )
        }
    }

    private func realPathSync(_ path: String) -> String? {
        guard let cResolved = realpath(path, nil) else {
            return nil
        }
        defer { free(cResolved) }
        return String(cString: cResolved)
    }

    private func mapPosixFileType(_ mode: mode_t) -> FileEntryType {
        switch mode & S_IFMT {
        case S_IFREG:
            return .regularFile
        case S_IFDIR:
            return .directory
        case S_IFLNK:
            return .symbolicLink
        case S_IFIFO:
            return .fifo
        case S_IFSOCK:
            return .socket
        case S_IFBLK:
            return .blockDevice
        case S_IFCHR:
            return .characterDevice
        default:
            return .unknown
        }
    }

    private func dateFromTimespec(_ ts: timespec) -> Date {
        let interval = TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
        return Date(timeIntervalSince1970: interval)
    }

    private func withMaterializationDisabled<T>(_ body: () throws -> T) throws -> T {
        errno = 0
        let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if previousPolicy == -1 {
            let err = errno
            throw SpaceGuardError.systemCallFailed(
                operation: "getiopolicy_np",
                path: "",
                errnoCode: err
            )
        }

        if previousPolicy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
            errno = 0
            if setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            ) == -1 {
                let err = errno
                throw SpaceGuardError.systemCallFailed(
                    operation: "setiopolicy_np",
                    path: "",
                    errnoCode: err
                )
            }
        }

        defer {
            if previousPolicy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
                _ = setiopolicy_np(
                    IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                    IOPOL_SCOPE_THREAD,
                    previousPolicy
                )
            }
        }

        return try body()
    }
}

/// 移动与账本记账之间的未决对账状态。
public enum ReconciliationState: String, Codable, Sendable, Equatable {
    /// 已独占领取，正在执行移动，尚未落盘终态
    case inFlight
    /// 适配器已返回废纸篓路径，但账本记账失败，需人工或对账流程核实
    case movedPendingLedger
    /// 适配器未返回有效去向路径，结果不明，需对账暂停
    case unresolvedDestination
}

/// 单条目的持久化未决/对账记录。
public struct ReconciliationRecord: Codable, Sendable, Equatable {
    /// 所属操作 ID
    public let operationID: UUID
    /// 目标条目 ID
    public let itemID: UUID
    /// 原规范化路径
    public let originalPath: String
    /// 适配器返回的废纸篓路径（若有）
    public let trashPath: String?
    /// 当前未决对账状态
    public let state: ReconciliationState
    /// 错误或暂停原因说明
    public let errorReason: String?
    /// 最近更新时间
    public let updatedAt: Date

    /// 创建对账记录。
    public init(
        operationID: UUID,
        itemID: UUID,
        originalPath: String,
        trashPath: String? = nil,
        state: ReconciliationState,
        errorReason: String? = nil,
        updatedAt: Date
    ) {
        self.operationID = operationID
        self.itemID = itemID
        self.originalPath = originalPath
        self.trashPath = trashPath
        self.state = state
        self.errorReason = errorReason
        self.updatedAt = updatedAt
    }
}

/// 原子持久化对账日志（用于在移动与账本落盘之间提供独占领取与崩溃/记账失败可恢复对账状态）。
public final class ReconciliationJournal: @unchecked Sendable {
    private let lock = NSLock()
    private let journalURL: URL

    /// 基于主数据库文件路径构造对应的对账日志文件路径。
    public static func defaultURL(forDatabaseURL databaseURL: URL) -> URL {
        databaseURL.appendingPathExtension("reconciliation.json")
    }

    /// 创建原子对账日志实例。
    public init(journalURL: URL) {
        self.journalURL = journalURL
    }

    /// 独占领取指定条目进入 `inFlight` 状态；若该条目已存在未决记录则拒绝重复领取。
    public func claimInFlight(
        operationID: UUID,
        itemID: UUID,
        originalPath: String,
        at date: Date
    ) throws {
        try lock.withLock {
            var all = try loadLocked()
            if let existing = all.first(where: { $0.operationID == operationID && $0.itemID == itemID }) {
                throw SpaceGuardError.storageError(
                    reason: "条目 \(itemID.uuidString) 处于未决对账状态（\(existing.state.rawValue)），拒绝重复领取"
                )
            }
            all.append(
                ReconciliationRecord(
                    operationID: operationID,
                    itemID: itemID,
                    originalPath: originalPath,
                    trashPath: nil,
                    state: .inFlight,
                    errorReason: nil,
                    updatedAt: date
                )
            )
            try saveLocked(all)
        }
    }

    /// 将已领取条目更新为需要暂停对账的未决状态（如记账失败或去向不明）。
    public func markPendingReconciliation(
        operationID: UUID,
        itemID: UUID,
        originalPath: String,
        state: ReconciliationState,
        trashPath: String?,
        errorReason: String,
        at date: Date
    ) throws {
        try lock.withLock {
            var all = try loadLocked()
            all.removeAll { $0.operationID == operationID && $0.itemID == itemID }
            all.append(
                ReconciliationRecord(
                    operationID: operationID,
                    itemID: itemID,
                    originalPath: originalPath,
                    trashPath: trashPath,
                    state: state,
                    errorReason: errorReason,
                    updatedAt: date
                )
            )
            try saveLocked(all)
        }
    }

    /// 结算并清除指定条目的未决对账记录（仅在移动失败且确定未移动，或移动且记账均成功后调用）。
    public func settle(operationID: UUID, itemID: UUID) throws {
        try lock.withLock {
            var all = try loadLocked()
            let beforeCount = all.count
            all.removeAll { $0.operationID == operationID && $0.itemID == itemID }
            if all.count != beforeCount {
                try saveLocked(all)
            }
        }
    }

    /// 查询指定操作关联的所有未决对账记录。
    public func records(forOperationID operationID: UUID) throws -> [ReconciliationRecord] {
        try lock.withLock {
            try loadLocked().filter { $0.operationID == operationID }
        }
    }

    private func loadLocked() throws -> [ReconciliationRecord] {
        guard FileManager.default.fileExists(atPath: journalURL.path) else {
            return []
        }
        let data = try Data(contentsOf: journalURL)
        return try JSONDecoder().decode([ReconciliationRecord].self, from: data)
    }

    private func saveLocked(_ records: [ReconciliationRecord]) throws {
        if records.isEmpty {
            if FileManager.default.fileExists(atPath: journalURL.path) {
                try FileManager.default.removeItem(at: journalURL)
            }
            return
        }
        let parentDir = journalURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(records)
        try data.write(to: journalURL, options: .atomic)
    }
}

/// 将 Foundation 文件系统错误映射为结构化 `SpaceGuardError`。
func mapFileManagerError(_ error: Error, operation: String, path: String) -> SpaceGuardError {
    let nsError = error as NSError
    if nsError.domain == NSPOSIXErrorDomain {
        let code = Int32(nsError.code)
        if code == EACCES || code == EPERM {
            return .permissionDenied(path: path, errnoCode: code)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: code)
    }
    if nsError.domain == NSCocoaErrorDomain {
        if nsError.code == NSFileReadNoPermissionError || nsError.code == NSFileWriteNoPermissionError {
            return .permissionDenied(path: path, errnoCode: EACCES)
        }
        if nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
            return .systemCallFailed(operation: operation, path: path, errnoCode: ENOENT)
        }
    }
    return .systemCallFailed(operation: operation, path: path, errnoCode: Int32(nsError.code))
}
