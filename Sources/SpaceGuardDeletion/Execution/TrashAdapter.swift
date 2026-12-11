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

    /// 基于不可变清单条目与已解析目标路径将目标移入废纸篓。
    ///
    /// 该入口仅负责透传执行器核验后的 `OperationManifestItem` 与 `resolvedPath`；
    /// 仅凭父目录句柄与末端名称重命名并不能证明源对象身份已原子绑定，调用前不得将其表述为已完成源对象身份绑定。
    /// - Parameters:
    ///   - verifiedItem: 经过执行前复核的不可变清单条目（携带 `FileIdentity`、类型、字节数与修改时间）。
    ///   - resolvedPath: 执行前核验解析得到的目标路径。
    /// - Returns: 移入废纸篓后的目标绝对路径。
    func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String
}

public extension TrashAdapting {
    /// 默认向后兼容实现：未覆写清单条目透传入口的适配器仍委托至 `moveToTrash(at:)`。
    func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        try moveToTrash(at: resolvedPath)
    }
}

/// 阶段稿默认启用的显式停用废纸篓适配器。
///
/// 在具备可验证的源身份原子保证或等价受控前提前，不可证明源身份的搬移操作保持默认停用拒绝，
/// 绝不执行无原子源身份保证的磁盘移动，也不触碰真实 `~/.Trash`。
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

    public func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        try moveToTrash(at: resolvedPath)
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
        try Self.withMaterializationDisabled {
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

            let fileType = Self.mapPosixFileType(statBuf.st_mode)
            let identity = Self.fileIdentity(from: statBuf)
            let logicalBytes = Int64(statBuf.st_size)
            let modifiedAt = Self.dateFromTimespec(statBuf.st_mtimespec)
            let resolvedPath = realPathSync(item.canonicalPath)

            return LiveTargetObservation(
                resolvedPath: resolvedPath,
                observedIdentity: identity,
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

    internal static func fileIdentity(from statBuf: stat) -> FileIdentity {
        FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: statBuf.st_dev)),
            fileID: UInt64(statBuf.st_ino)
        )
    }

    internal static func mapPosixFileType(_ mode: mode_t) -> FileEntryType {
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

    internal static func dateFromTimespec(_ ts: timespec) -> Date {
        let interval = TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
        return Date(timeIntervalSince1970: interval)
    }

    internal static func withMaterializationDisabled<T>(_ body: () throws -> T) throws -> T {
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

/// 删除执行与撤销还原之间的未决对账状态。
public enum ReconciliationState: String, Codable, Sendable, Equatable {
    /// 已独占领取执行，正在调用适配器移入废纸篓
    case inFlight
    /// 适配器已返回废纸篓路径，但账本记账失败，需对账暂停
    case movedPendingLedger
    /// 适配器未返回有效去向路径，结果不明，需对账暂停
    case unresolvedDestination
    /// 适配器在移动阶段抛出异常（结果可能不明），保留未决暂停
    case unresolvedExecution
    /// 已独占领取撤销，正在调用适配器执行还原
    case undoInFlight
    /// 还原适配器已执行，但账本更新 `.restored` 失败，需对账暂停
    case restoredPendingLedger
    /// 还原适配器在还原阶段抛出异常（结果可能不明），保留未决暂停
    case unresolvedUndo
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

/// 以磁盘文件为单一权威事实的原子持久化对账日志。
///
/// 通过 POSIX `flock` 跨实例/跨进程排他锁保护磁盘读写，并严格按 `ENOENT` 区分“首次无文件”
/// 与“权限拒绝/解码损坏”；任何读取或解码失败（非 `ENOENT`）立即抛出错误并锁定停止，绝不报告空记录。
public final class ReconciliationJournal: @unchecked Sendable {
    private let journalURL: URL
    private let lockFileURL: URL
    private let onDiskLoad: (@Sendable () -> Void)?

    /// 基于主数据库文件路径构造对应的对账日志文件路径。
    public static func defaultURL(forDatabaseURL databaseURL: URL) -> URL {
        databaseURL.appendingPathExtension("reconciliation.json")
    }

    /// 创建原子对账日志实例。
    public convenience init(journalURL: URL) {
        self.init(journalURL: journalURL, onDiskLoad: nil)
    }

    /// 仅供模块内测试观测真实磁盘加载次数的内部构造器。
    init(journalURL: URL, onDiskLoad: (@Sendable () -> Void)?) {
        self.journalURL = journalURL
        self.lockFileURL = journalURL.appendingPathExtension("lock")
        self.onDiskLoad = onDiskLoad
    }

    /// 独占领取指定条目进入初始未决状态（`inFlight` 或 `undoInFlight`）；若已存在未决记录则拒绝重复领取。
    public func claimInFlight(
        operationID: UUID,
        itemID: UUID,
        originalPath: String,
        trashPath: String? = nil,
        initialState: ReconciliationState = .inFlight,
        at date: Date
    ) throws {
        try withDiskLock {
            var all = try loadFromDiskAuthoritatively()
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
                    trashPath: trashPath,
                    state: initialState,
                    errorReason: nil,
                    updatedAt: date
                )
            )
            try saveToDiskAtomically(all)
        }
    }

    /// 将已领取条目更新为需要暂停对账的未决状态。
    public func markPendingReconciliation(
        operationID: UUID,
        itemID: UUID,
        originalPath: String,
        state: ReconciliationState,
        trashPath: String?,
        errorReason: String,
        at date: Date
    ) throws {
        try withDiskLock {
            var all = try loadFromDiskAuthoritatively()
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
            try saveToDiskAtomically(all)
        }
    }

    /// 结清并清除指定条目的未决对账记录（仅在移动与账本记账均确认成功后调用）。
    public func settle(operationID: UUID, itemID: UUID) throws {
        try withDiskLock {
            var all = try loadFromDiskAuthoritatively()
            let beforeCount = all.count
            all.removeAll { $0.operationID == operationID && $0.itemID == itemID }
            if all.count != beforeCount {
                try saveToDiskAtomically(all)
            }
        }
    }

    /// 在单次跨进程文件锁内权威读取全部未决对账记录快照（读取异常或解码损坏时直接抛出错误，绝不返回空数组）。
    func allRecordsSnapshot() throws -> [ReconciliationRecord] {
        try withDiskLock {
            try loadFromDiskAuthoritatively()
        }
    }

    /// 查询指定操作关联的所有未决对账记录（读取异常或解码损坏时直接抛出错误，绝不返回空数组）。
    public func records(forOperationID operationID: UUID) throws -> [ReconciliationRecord] {
        try allRecordsSnapshot().filter { $0.operationID == operationID }
    }

    private func withDiskLock<T>(_ body: () throws -> T) throws -> T {
        let parentDir = lockFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw SpaceGuardError.storageError(reason: "创建对账锁目录失败: \(error.localizedDescription)")
        }

        errno = 0
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            let err = errno
            if err == EACCES || err == EPERM {
                throw SpaceGuardError.permissionDenied(path: lockFileURL.path, errnoCode: err)
            }
            throw SpaceGuardError.systemCallFailed(operation: "open", path: lockFileURL.path, errnoCode: err)
        }
        defer { close(fd) }

        errno = 0
        guard flock(fd, LOCK_EX) == 0 else {
            let err = errno
            throw SpaceGuardError.systemCallFailed(operation: "flock", path: lockFileURL.path, errnoCode: err)
        }
        defer { _ = flock(fd, LOCK_UN) }

        return try body()
    }

    /// 严格按 `ENOENT` 区分“首次无文件”与“读取错误/损坏”；非 `ENOENT` 立即报错停止，绝不返回空数组。
    private func loadFromDiskAuthoritatively() throws -> [ReconciliationRecord] {
        onDiskLoad?()
        do {
            let data = try Data(contentsOf: journalURL)
            return try JSONDecoder().decode([ReconciliationRecord].self, from: data)
        } catch let error as NSError {
            if isNoSuchFileError(error) {
                return []
            }
            throw SpaceGuardError.storageError(
                reason: "对账日志读取或解码失败（\(journalURL.path)），已锁定停止: \(error.localizedDescription)"
            )
        }
    }

    private func saveToDiskAtomically(_ records: [ReconciliationRecord]) throws {
        if records.isEmpty {
            errno = 0
            if unlink(journalURL.path) != 0 {
                let err = errno
                if err != ENOENT {
                    throw SpaceGuardError.systemCallFailed(operation: "unlink", path: journalURL.path, errnoCode: err)
                }
            }
            return
        }
        let data = try JSONEncoder().encode(records)
        do {
            try data.write(to: journalURL, options: .atomic)
        } catch {
            throw SpaceGuardError.storageError(reason: "写入对账日志失败: \(error.localizedDescription)")
        }
    }

    private func isNoSuchFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isNoSuchFileError(underlying)
        }
        return false
    }
}
