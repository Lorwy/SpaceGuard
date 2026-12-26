import Foundation
import SpaceGuardCore

/// 分层风险确认凭据，用于将用户显式确认与特定不可变 `OperationManifest` 强绑定。
///
/// 所有确认字段均默认 `false`，严禁任何隐式或默认同意；调用方必须根据清单风险等级显式传入对应确认标记。
/// - `R1`：需要常规清单确认（`isR1Confirmed == true`）；
/// - `R2`：需要常规确认 + 针对该清单的显式 `R2` 确认（`isR2ExplicitlyConfirmed == true`）；
/// - `R3`：除常规与 `R2` 确认外，必须具备额外的 `R3` 高影响二次确认（`isR3ExtraConfirmed == true` + 非空确认原因与匹配计数）；
/// - `R0` / `R4`：底层一律不可授权、不可确认。
public struct RiskConfirmation: Sendable, Hashable, Codable {
    /// 绑定的不可变清单 ID
    public let manifestID: UUID

    /// 绑定的不可变清单内容指纹
    public let manifestFingerprint: String

    /// 常规清单确认（覆盖 `R1` 及事务执行基础确认，默认 `false`）
    public let isR1Confirmed: Bool

    /// `R2` 风险等级显式确认（默认 `false`）
    public let isR2ExplicitlyConfirmed: Bool

    /// `R3` 高影响数据额外二次确认（默认 `false`）
    public let isR3ExtraConfirmed: Bool

    /// `R3` 二次确认原因说明（含 `R3` 条目时必填）
    public let r3ConfirmationReason: String?

    /// `R3` 二次确认覆盖的条目数量（含 `R3` 条目时须与清单实际 `R3` 条目数一致）
    public let r3ConfirmedItemCount: Int?

    /// 确认操作发起方标识（例如 `"user"`）
    public let confirmedBy: String

    /// 确认签发时间
    public let confirmedAt: Date

    /// 创建分层风险确认凭据（全部确认标记默认 `false`，强制调用方显式确认）。
    public init(
        manifestID: UUID,
        manifestFingerprint: String,
        isR1Confirmed: Bool = false,
        isR2ExplicitlyConfirmed: Bool = false,
        isR3ExtraConfirmed: Bool = false,
        r3ConfirmationReason: String? = nil,
        r3ConfirmedItemCount: Int? = nil,
        confirmedBy: String = "user",
        confirmedAt: Date = Date()
    ) {
        self.manifestID = manifestID
        self.manifestFingerprint = manifestFingerprint
        self.isR1Confirmed = isR1Confirmed
        self.isR2ExplicitlyConfirmed = isR2ExplicitlyConfirmed
        self.isR3ExtraConfirmed = isR3ExtraConfirmed
        self.r3ConfirmationReason = r3ConfirmationReason
        self.r3ConfirmedItemCount = r3ConfirmedItemCount
        self.confirmedBy = confirmedBy
        self.confirmedAt = confirmedAt
    }

    /// 便捷构造：绑定到指定 `OperationManifest`（全部确认标记仍默认 `false`）。
    public init(
        manifest: OperationManifest,
        isR1Confirmed: Bool = false,
        isR2ExplicitlyConfirmed: Bool = false,
        isR3ExtraConfirmed: Bool = false,
        r3ConfirmationReason: String? = nil,
        r3ConfirmedItemCount: Int? = nil,
        confirmedBy: String = "user",
        confirmedAt: Date = Date()
    ) {
        self.init(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            isR1Confirmed: isR1Confirmed,
            isR2ExplicitlyConfirmed: isR2ExplicitlyConfirmed,
            isR3ExtraConfirmed: isR3ExtraConfirmed,
            r3ConfirmationReason: r3ConfirmationReason,
            r3ConfirmedItemCount: r3ConfirmedItemCount,
            confirmedBy: confirmedBy,
            confirmedAt: confirmedAt
        )
    }
}
