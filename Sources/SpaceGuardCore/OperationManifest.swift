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

/// 不可变删除事务清单（在进入废纸篓执行器前须通过 `validateForDeletion(denylist:)` 门禁）。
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

    /// 执行删除前安全门禁校验：逐项拒绝 `R0`/`R4` 风险等级以及命中 `HardcodedDenylist` 的条目。
    /// - Parameter denylist: 用于校验的硬编码 Denylist 实例。
    public func validateForDeletion(denylist: HardcodedDenylist = HardcodedDenylist()) throws {
        for item in items {
            guard item.riskLevel.isDeletable else {
                throw SpaceGuardError.riskLevelBlocked(
                    path: item.canonicalPath,
                    riskLevel: item.riskLevel
                )
            }
            try denylist.validateDeletable(path: item.canonicalPath)
        }
    }
}
