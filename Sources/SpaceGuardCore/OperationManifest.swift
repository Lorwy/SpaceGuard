import Foundation

/// 删除或清理事务的操作类型。
public enum OperationType: String, Sendable, Hashable, Codable, CaseIterable {
    /// 常规安全移入废纸篓
    case trash
    /// 应用卸载及关联残留清理
    case uninstall
    /// 重复文件去重清理
    case dedupeTrash
    /// 批量规则清理
    case cleanup
}

/// 事务清单单条目的执行状态。
public enum OperationItemStatus: String, Sendable, Hashable, Codable, CaseIterable {
    /// 等待执行
    case pending
    /// 已成功移入废纸篓
    case completed
    /// 因规则或前置条件跳过
    case skipped
    /// `lstat` TOCTOU 复核不一致，已安全中止该条目
    case toctouMismatch
    /// 执行失败
    case failed
    /// 已从废纸篓还原
    case restored
}

/// 不可变删除事务中的单个目标条目快照（用于执行前 `lstat` TOCTOU 复核与撤销审计）。
public struct OperationManifestItem: Sendable, Hashable, Codable, Identifiable {
    /// 条目唯一标识
    public let id: UUID

    /// 文件系统底层身份（`volumeID` + `fileID`）
    public let identity: FileIdentity

    /// 规范化绝对路径
    public let canonicalPath: String

    /// 扫描观测到的条目类型
    public let fileType: FileEntryType

    /// 扫描观测到的逻辑字节大小
    public let logicalBytes: Int64

    /// 扫描观测到的修改时间（`mtime`）
    public let modifiedAt: Date?

    /// 条目风险等级
    public let riskLevel: RiskLevel

    /// 命中规则标识（若有）
    public let ruleID: String?

    /// 创建事务条目快照。
    public init(
        id: UUID = UUID(),
        identity: FileIdentity,
        canonicalPath: String,
        fileType: FileEntryType,
        logicalBytes: Int64,
        modifiedAt: Date? = nil,
        riskLevel: RiskLevel,
        ruleID: String? = nil
    ) {
        self.id = id
        self.identity = identity
        self.canonicalPath = canonicalPath
        self.fileType = fileType
        self.logicalBytes = logicalBytes
        self.modifiedAt = modifiedAt
        self.riskLevel = riskLevel
        self.ruleID = ruleID
    }
}

/// 真实删除执行前由 `lstat` 与路径解析确认的条目实测快照。
///
/// 清单入队仅做词法预检；真正授权执行删除前，执行器必须提供全部已确认字段，任一字段缺失即按 Fail-Closed 拒绝。
public struct ConfirmedTargetSnapshot: Sendable, Hashable {
    /// 经文件系统解析后的真实路径（如 `realpath` 或无符号链接穿透路径）
    public let resolvedPath: String?

    /// 实时 `lstat` 观测到的卷与 inode 身份
    public let observedIdentity: FileIdentity?

    /// 实时 `lstat` 观测到的条目类型
    public let observedFileType: FileEntryType?

    /// 创建实测快照。
    public init(
        resolvedPath: String?,
        observedIdentity: FileIdentity?,
        observedFileType: FileEntryType?
    ) {
        self.resolvedPath = resolvedPath
        self.observedIdentity = observedIdentity
        self.observedFileType = observedFileType
    }
}

/// 不可变删除事务清单。
///
/// 契约分层说明：
/// 1. `preflightValidate(denylist:)` 仅在清单入队前执行风险等级与路径词法/Denylist 预检，**不构成最终执行许可**；
/// 2. 真正的执行许可必须由后续 `SpaceGuardDeletion` 执行器在 `lstat` 确认真实路径、卷与条目身份后，调用 `verifyExecutionPreconditions(for:snapshot:denylist:)` 核验通过。
public struct OperationManifest: Sendable, Hashable, Codable, Identifiable {
    /// 事务唯一标识
    public let id: UUID

    /// 清单创建时间
    public let createdAt: Date

    /// 事务操作类型
    public let operationType: OperationType

    /// 待执行条目列表
    public let items: [OperationManifestItem]

    /// 预计可回收总字节数；含无法估算条目时可为 `nil`
    public let estimatedReclaimableBytes: Int64?

    /// 创建不可变删除事务清单。
    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        operationType: OperationType,
        items: [OperationManifestItem],
        estimatedReclaimableBytes: Int64? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.operationType = operationType
        self.items = items
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
    }

    /// 清单入队前词法预检：校验清单条目 ID 唯一性，并逐项拒绝 `R0`/`R4` 风险等级以及命中 `HardcodedDenylist` 的条目。
    ///
    /// 注意：本方法仅做词法与策略预检，不替代执行器在真实删除前的 `lstat` 身份与路径核验。
    /// - Parameter denylist: 用于校验的硬编码 Denylist 实例。
    public func preflightValidate(denylist: HardcodedDenylist = HardcodedDenylist()) throws {
        var seenIDs = Set<UUID>()
        for item in items {
            guard seenIDs.insert(item.id).inserted else {
                throw SpaceGuardError.toctouMismatch(
                    path: item.canonicalPath,
                    reason: "清单内存在重复条目 ID: \(item.id.uuidString)"
                )
            }
            guard item.riskLevel.isDeletable else {
                throw SpaceGuardError.riskLevelBlocked(
                    path: item.canonicalPath,
                    riskLevel: item.riskLevel
                )
            }
            try denylist.validateDeletable(
                path: item.canonicalPath,
                isDirectory: item.fileType == .directory
            )
        }
    }

    /// 按当前清单内唯一条目 ID 执行契约级前置条件核验。
    ///
    /// 本方法会确认条目必须唯一登记在当前不可变清单中，并核验实测快照与清单记录的卷、条目身份及类型一致及双路径 Denylist 复核；
    /// **仍非原子文件系统执行许可**（真实原子执行与 TOCTOU 闭环由后续 `SpaceGuardDeletion` 在废纸篓操作时完成）。
    /// - Parameters:
    ///   - itemID: 当前清单内待核验的条目唯一 ID。
    ///   - snapshot: 执行器实时观测到的目标快照；任一解析字段缺失均 Fail-Closed 拒绝。
    ///   - denylist: 硬编码 Denylist 实例。
    public func verifyExecutionPreconditions(
        forItemID itemID: UUID,
        snapshot: ConfirmedTargetSnapshot?,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws {
        let matchedItems = items.filter { $0.id == itemID }
        guard !matchedItems.isEmpty else {
            throw SpaceGuardError.toctouMismatch(
                path: snapshot?.resolvedPath ?? "<unregistered:\(itemID.uuidString)>",
                reason: "目标条目未在当前不可变清单中登记"
            )
        }
        guard matchedItems.count == 1, let item = matchedItems.first else {
            throw SpaceGuardError.toctouMismatch(
                path: matchedItems.first?.canonicalPath ?? "<duplicate:\(itemID.uuidString)>",
                reason: "当前清单存在重复条目 ID，无法唯一核验: \(itemID.uuidString)"
            )
        }

        guard item.riskLevel.isDeletable else {
            throw SpaceGuardError.riskLevelBlocked(
                path: item.canonicalPath,
                riskLevel: item.riskLevel
            )
        }

        guard let snapshot,
              let resolvedPath = snapshot.resolvedPath,
              let observedIdentity = snapshot.observedIdentity,
              let observedFileType = snapshot.observedFileType else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "真实路径、卷或条目身份未能确认，拒绝通过前置条件核验"
            )
        }

        guard observedIdentity == item.identity else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "卷或文件节点身份发生变更"
            )
        }

        guard observedFileType == item.fileType else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "文件系统条目类型发生变更"
            )
        }

        try denylist.validateDeletable(
            path: item.canonicalPath,
            resolvedPath: resolvedPath,
            isDirectory: observedFileType == .directory
        )
    }
}
