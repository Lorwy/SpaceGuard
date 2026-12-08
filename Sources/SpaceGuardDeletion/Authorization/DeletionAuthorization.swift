import Foundation
import SpaceGuardCore

/// 不可变删除授权令牌，严格绑定清单 ID、内容指纹、已授权条目集合、分层风险确认及有效期。
///
/// 任意条目增删改导致清单指纹变化、超过过期时间或被显式取消后，本令牌均自动失效并要求重新确认。
public struct DeletionAuthorization: Sendable, Hashable, Codable, Identifiable {
    /// 授权令牌自身唯一标识
    public let id: UUID

    /// 绑定的不可变清单 ID
    public let manifestID: UUID

    /// 绑定的不可变清单内容指纹
    public let manifestFingerprint: String

    /// 本次授权覆盖的条目 ID 集合
    public let authorizedItemIDs: Set<UUID>

    /// 分层风险确认凭据
    public let confirmation: RiskConfirmation

    /// 授权签发时间
    public let issuedAt: Date

    /// 授权过期时间（`now >= expiresAt` 立即失效）
    public let expiresAt: Date

    /// 是否已被取消
    public let isRevoked: Bool

    /// 取消时间（若已取消）
    public let revokedAt: Date?

    /// 取消原因（若已取消）
    public let revocationReason: String?

    /// 内部构造授权令牌。
    public init(
        id: UUID = UUID(),
        manifestID: UUID,
        manifestFingerprint: String,
        authorizedItemIDs: Set<UUID>,
        confirmation: RiskConfirmation,
        issuedAt: Date,
        expiresAt: Date,
        isRevoked: Bool = false,
        revokedAt: Date? = nil,
        revocationReason: String? = nil
    ) {
        self.id = id
        self.manifestID = manifestID
        self.manifestFingerprint = manifestFingerprint
        self.authorizedItemIDs = authorizedItemIDs
        self.confirmation = confirmation
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.isRevoked = isRevoked
        self.revokedAt = revokedAt
        self.revocationReason = revocationReason
    }

    /// 针对不可变清单与分层风险确认签发授权令牌。
    /// - Parameters:
    ///   - manifest: 待授权的不可变清单。
    ///   - confirmation: 用户/调用方提供的分层风险确认凭据。
    ///   - now: 当前时间（可注入用于确定性测试）。
    ///   - ttl: 授权有效期（秒，必须大于 0，默认 300 秒）。
    ///   - denylist: 硬编码 Denylist 实例。
    /// - Returns: 绑定当前清单指纹与全部条目 ID 的不可变授权令牌。
    public static func authorize(
        manifest: OperationManifest,
        confirmation: RiskConfirmation,
        now: Date = Date(),
        ttl: TimeInterval = 300,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws -> DeletionAuthorization {
        let manifestScope = "<manifest:\(manifest.id.uuidString)>"

        guard ttl > 0 else {
            throw SpaceGuardError.toctouMismatch(
                path: manifestScope,
                reason: "授权有效期 ttl 必须大于 0"
            )
        }

        guard !manifest.items.isEmpty else {
            throw SpaceGuardError.toctouMismatch(
                path: manifestScope,
                reason: "空清单不允许签发删除授权"
            )
        }

        // 先执行静态清单门禁（唯一 ID、R0/R4、Denylist）
        try manifest.preflightValidate(denylist: denylist)

        // 额外核验文件身份唯一性，防止绕过 ManifestBuilder 直接构造的重复身份清单进入授权
        var seenIdentities = Set<FileIdentity>()
        for item in manifest.items {
            guard seenIdentities.insert(item.identity).inserted else {
                throw SpaceGuardError.toctouMismatch(
                    path: item.canonicalPath,
                    reason: "清单内存在重复文件系统身份: \(item.identity.volumeID):\(item.identity.fileID)"
                )
            }
        }

        guard confirmation.manifestID == manifest.id else {
            throw SpaceGuardError.toctouMismatch(
                path: manifestScope,
                reason: "风险确认绑定的清单 ID 与当前清单不一致"
            )
        }

        guard confirmation.manifestFingerprint == manifest.fingerprint else {
            throw SpaceGuardError.toctouMismatch(
                path: manifestScope,
                reason: "清单内容已变更，风险确认指纹不匹配，请重新确认"
            )
        }

        try validateConfirmationLevels(for: manifest.items, confirmation: confirmation, scopePath: manifestScope)

        return DeletionAuthorization(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            authorizedItemIDs: Set(manifest.items.map(\.id)),
            confirmation: confirmation,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(ttl),
            isRevoked: false
        )
    }

    /// 生成已取消状态的授权令牌副本（原值保持不可变）。
    /// - Parameters:
    ///   - date: 取消时间。
    ///   - reason: 取消原因说明。
    /// - Returns: 标记为已取消的新 `DeletionAuthorization`。
    public func revoked(at date: Date = Date(), reason: String = "用户取消授权") -> DeletionAuthorization {
        DeletionAuthorization(
            id: id,
            manifestID: manifestID,
            manifestFingerprint: manifestFingerprint,
            authorizedItemIDs: authorizedItemIDs,
            confirmation: confirmation,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            isRevoked: true,
            revokedAt: date,
            revocationReason: reason
        )
    }

    /// 校验当前授权令牌对指定清单内单个条目是否仍然有效。
    /// - Parameters:
    ///   - itemID: 待执行校验的条目 ID。
    ///   - manifest: 当前待核验的不可变清单。
    ///   - now: 当前时间（用于判断是否过期）。
    public func validate(
        for itemID: UUID,
        in manifest: OperationManifest,
        now: Date = Date()
    ) throws {
        let fallbackPath = "<item:\(itemID.uuidString)>"

        guard !isRevoked else {
            throw SpaceGuardError.cancelled
        }

        guard now < expiresAt else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "删除授权已过期，请重新确认"
            )
        }

        guard manifest.id == manifestID else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "授权绑定的清单 ID 与当前清单不一致"
            )
        }

        guard manifest.fingerprint == manifestFingerprint else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "清单内容或指纹已发生变更，旧授权已失效，请重新确认"
            )
        }

        guard authorizedItemIDs.contains(itemID) else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "目标条目未被当前授权令牌覆盖"
            )
        }

        let matched = manifest.items.filter { $0.id == itemID }
        guard matched.count == 1, let item = matched.first else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: matched.isEmpty ? "目标条目未在当前不可变清单中登记" : "当前清单存在重复条目 ID: \(itemID.uuidString)"
            )
        }

        guard item.riskLevel.isDeletable else {
            throw SpaceGuardError.riskLevelBlocked(
                path: item.canonicalPath,
                riskLevel: item.riskLevel
            )
        }

        try Self.validateConfirmationLevels(
            for: [item],
            confirmation: confirmation,
            scopePath: item.canonicalPath,
            expectedR3Count: manifest.items.filter { $0.riskLevel == .r3 }.count
        )
    }

    /// 校验分层风险确认是否满足目标条目的最低门禁要求。
    private static func validateConfirmationLevels(
        for items: [OperationManifestItem],
        confirmation: RiskConfirmation,
        scopePath: String,
        expectedR3Count: Int? = nil
    ) throws {
        if let blocked = items.first(where: { !$0.riskLevel.isDeletable }) {
            throw SpaceGuardError.riskLevelBlocked(
                path: blocked.canonicalPath,
                riskLevel: blocked.riskLevel
            )
        }

        let maxRisk = items.map(\.riskLevel).max() ?? .r1

        guard confirmation.standardConfirmed else {
            throw SpaceGuardError.riskLevelBlocked(
                path: scopePath,
                riskLevel: maxRisk
            )
        }

        let requiresR2 = items.contains { $0.riskLevel == .r2 || $0.riskLevel == .r3 }
        if requiresR2, !confirmation.r2Confirmed {
            let targetPath = items.first(where: { $0.riskLevel == .r2 || $0.riskLevel == .r3 })?.canonicalPath ?? scopePath
            throw SpaceGuardError.riskLevelBlocked(
                path: targetPath,
                riskLevel: .r2
            )
        }

        let r3Items = items.filter { $0.riskLevel == .r3 }
        if !r3Items.isEmpty {
            let targetPath = r3Items.first?.canonicalPath ?? scopePath
            let trimmedReason = confirmation.r3ConfirmationReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let targetR3Count = expectedR3Count ?? r3Items.count
            guard confirmation.r3ExtraConfirmed,
                  !trimmedReason.isEmpty,
                  confirmation.r3ConfirmedItemCount == targetR3Count else {
                throw SpaceGuardError.riskLevelBlocked(
                    path: targetPath,
                    riskLevel: .r3
                )
            }
        }
    }
}
