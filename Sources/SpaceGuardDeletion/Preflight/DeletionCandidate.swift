import Foundation
import SpaceGuardCore

/// 待进入删除事务清单的候选条目（由扫描器或规则引擎产出，尚未绑定为不可变清单）。
public struct DeletionCandidate: Sendable, Identifiable, Hashable {
    /// 候选条目唯一标识
    public let id: UUID

    /// 文件系统底层身份（`volumeID` + `fileID`）
    public let identity: FileIdentity

    /// 规范化绝对路径
    public let canonicalPath: String

    /// 可选的真实解析路径（例如符号链接穿透后的 `realpath`）
    public let resolvedPath: String?

    /// 扫描观测到的条目类型
    public let fileType: FileEntryType

    /// 扫描观测到的逻辑字节大小（仅用于 TOCTOU 复核，不等价于可释放物理空间）
    public let logicalBytes: Int64

    /// 可信的保守预计可释放字节数（稀疏文件、克隆共享、硬链接或云占位无法保守估算时必须为 `nil`）
    public let estimatedReclaimableBytes: Int64?

    /// 扫描观测到的修改时间（`mtime`）
    public let modifiedAt: Date?

    /// 条目风险等级
    public let riskLevel: RiskLevel

    /// 命中规则标识（若有）
    public let ruleID: String?

    /// 是否已被明确选中进入本次删除清单（不确定项默认不选）
    public let isSelected: Bool

    /// 是否被标记为不确定项（如语义或归属存在疑义；默认不选，未明确选中则不进入清单）
    public let isUncertaintyFlagged: Bool

    /// 创建删除候选条目。
    /// - Parameters:
    ///   - id: 候选条目唯一标识，默认自动生成。
    ///   - identity: 文件系统底层身份。
    ///   - canonicalPath: 规范化绝对路径。
    ///   - resolvedPath: 可选的真实解析路径。
    ///   - fileType: 条目类型。
    ///   - logicalBytes: 逻辑字节大小。
    ///   - estimatedReclaimableBytes: 可信的保守预计可释放字节数，默认 `nil`（未知）。
    ///   - modifiedAt: 修改时间（`mtime`）。
    ///   - riskLevel: 风险等级。
    ///   - ruleID: 命中规则标识。
    ///   - isSelected: 是否明确选中，默认 `false`；不确定项默认不选。
    ///   - isUncertaintyFlagged: 是否标记为不确定项，默认 `false`。
    public init(
        id: UUID = UUID(),
        identity: FileIdentity,
        canonicalPath: String,
        resolvedPath: String? = nil,
        fileType: FileEntryType,
        logicalBytes: Int64,
        estimatedReclaimableBytes: Int64? = nil,
        modifiedAt: Date? = nil,
        riskLevel: RiskLevel,
        ruleID: String? = nil,
        isSelected: Bool = false,
        isUncertaintyFlagged: Bool = false
    ) {
        self.id = id
        self.identity = identity
        self.canonicalPath = canonicalPath
        self.resolvedPath = resolvedPath
        self.fileType = fileType
        self.logicalBytes = logicalBytes
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
        self.modifiedAt = modifiedAt
        self.riskLevel = riskLevel
        self.ruleID = ruleID
        self.isSelected = isSelected
        self.isUncertaintyFlagged = isUncertaintyFlagged
    }
}
