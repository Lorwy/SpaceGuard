import Foundation
import SpaceGuardCore

/// 分层风险确认凭据，用于将用户确认与特定不可变 `OperationManifest` 强绑定。
///
/// 风险分级门禁要求：
/// - `R1`：需要常规清单确认（`standardConfirmed == true`）；
/// - `R2`：需要常规确认 + 针对该清单的显式 `R2` 确认（`r2Confirmed == true`）；
/// - `R3`：除常规与 `R2` 确认外，必须具备额外的 `R3` 高影响二次确认（`r3ExtraConfirmed == true` + 非空确认原因与匹配计数）；
/// - `R0` / `R4`：底层一律不可授权、不可确认。
public struct RiskConfirmation: Sendable, Hashable, Codable {
    /// 绑定的不可变清单 ID
    public let manifestID: UUID

    /// 绑定的不可变清单内容指纹
    public let manifestFingerprint: String

    /// 常规清单确认（覆盖 `R1` 及事务执行基础确认）
    public let standardConfirmed: Bool

    /// `R2` 风险等级显式确认
    public let r2Confirmed: Bool

    /// `R3` 高影响数据额外二次确认
    public let r3ExtraConfirmed: Bool

    /// `R3` 二次确认原因说明（含 `R3` 条目时必填）
    public let r3ConfirmationReason: String?

    /// `R3` 二次确认覆盖的条目数量（含 `R3` 条目时须与清单实际 `R3` 条目数一致）
    public let r3ConfirmedItemCount: Int?

    /// 确认操作发起方标识（例如 `"user"`）
    public let confirmedBy: String

    /// 确认签发时间
    public let confirmedAt: Date

    /// 创建分层风险确认凭据。
    public init(
        manifestID: UUID,
        manifestFingerprint: String,
        standardConfirmed: Bool = true,
        r2Confirmed: Bool = false,
        r3ExtraConfirmed: Bool = false,
        r3ConfirmationReason: String? = nil,
        r3ConfirmedItemCount: Int? = nil,
        confirmedBy: String = "user",
        confirmedAt: Date = Date()
    ) {
        self.manifestID = manifestID
        self.manifestFingerprint = manifestFingerprint
        self.standardConfirmed = standardConfirmed
        self.r2Confirmed = r2Confirmed
        self.r3ExtraConfirmed = r3ExtraConfirmed
        self.r3ConfirmationReason = r3ConfirmationReason
        self.r3ConfirmedItemCount = r3ConfirmedItemCount
        self.confirmedBy = confirmedBy
        self.confirmedAt = confirmedAt
    }

    /// 便捷构造：直接绑定到指定 `OperationManifest`。
    public init(
        manifest: OperationManifest,
        standardConfirmed: Bool = true,
        r2Confirmed: Bool = false,
        r3ExtraConfirmed: Bool = false,
        r3ConfirmationReason: String? = nil,
        r3ConfirmedItemCount: Int? = nil,
        confirmedBy: String = "user",
        confirmedAt: Date = Date()
    ) {
        self.init(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            standardConfirmed: standardConfirmed,
            r2Confirmed: r2Confirmed,
            r3ExtraConfirmed: r3ExtraConfirmed,
            r3ConfirmationReason: r3ConfirmationReason,
            r3ConfirmedItemCount: r3ConfirmedItemCount,
            confirmedBy: confirmedBy,
            confirmedAt: confirmedAt
        )
    }
}
