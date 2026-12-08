import Foundation
import SpaceGuardCore

/// 不可变删除授权令牌句柄，绑定清单 ID、内容指纹、已授权条目集合与有效期。
///
/// 令牌的撤销与最终有效性以共享权威状态容器 `AuthorizationAuthority` 为唯一真实来源；
/// 任意持有方手里的旧 `DeletionAuthorization` 值拷贝在权威容器撤销、过期或清单指纹变更后均立即失效。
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

    /// 构造授权令牌句柄（必须经 `AuthorizationAuthority.issue(...)` 登记后方可生效）。
    public init(
        id: UUID = UUID(),
        manifestID: UUID,
        manifestFingerprint: String,
        authorizedItemIDs: Set<UUID>,
        confirmation: RiskConfirmation,
        issuedAt: Date,
        expiresAt: Date
    ) {
        self.id = id
        self.manifestID = manifestID
        self.manifestFingerprint = manifestFingerprint
        self.authorizedItemIDs = authorizedItemIDs
        self.confirmation = confirmation
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }
}

/// 共享权威授权状态容器（唯一真实来源）。
///
/// 负责签发、登记、实时校验与集中撤销删除授权；
/// 一旦在容器内执行 `revoke`，所有并发持有方手里的旧 `DeletionAuthorization` 令牌在校验时均立即失效。
public actor AuthorizationAuthority {
    private struct AuthorityRecord: Sendable {
        let token: DeletionAuthorization
        var isRevoked: Bool
        var revokedAt: Date?
        var revocationReason: String?
    }

    private var records: [UUID: AuthorityRecord] = [:]

    /// 创建共享权威授权状态容器。
    public init() {}

    /// 针对不可变清单与显式分层风险确认签发并登记授权令牌。
    /// - Parameters:
    ///   - manifest: 待授权的不可变清单。
    ///   - confirmation: 调用方显式提供的分层风险确认凭据。
    ///   - now: 当前时间（可注入用于确定性测试）。
    ///   - ttl: 授权有效期（秒，必须大于 0，默认 300 秒）。
    ///   - denylist: 硬编码 Denylist 实例。
    /// - Returns: 已在权威容器登记的不可变授权令牌句柄。
    public func issue(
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

        try manifest.preflightValidate(denylist: denylist)

        var seenIdentities = Set<FileIdentity>()
        for item in manifest.items {
            guard item.identity.isConfirmed else {
                throw SpaceGuardError.toctouMismatch(
                    path: item.canonicalPath,
                    reason: "清单条目的卷或文件节点身份未确认（零身份占位），拒绝签发授权"
                )
            }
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

        try Self.validateConfirmationLevels(for: manifest.items, confirmation: confirmation, scopePath: manifestScope)

        let token = DeletionAuthorization(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            authorizedItemIDs: Set(manifest.items.map(\.id)),
            confirmation: confirmation,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )

        records[token.id] = AuthorityRecord(
            token: token,
            isRevoked: false,
            revokedAt: nil,
            revocationReason: nil
        )
        return token
    }

    /// 在权威容器中立即撤销指定授权令牌；撤销后所有既有引用在后续校验时立即失效。
    /// - Parameters:
    ///   - authorizationID: 待撤销的授权令牌 ID。
    ///   - date: 撤销时间。
    ///   - reason: 撤销原因说明。
    public func revoke(
        authorizationID: UUID,
        at date: Date = Date(),
        reason: String = "用户取消授权"
    ) {
        if var existing = records[authorizationID] {
            existing.isRevoked = true
            existing.revokedAt = date
            existing.revocationReason = reason
            records[authorizationID] = existing
        }
    }

    /// 撤销绑定到指定清单 ID 的全部授权令牌。
    /// - Parameters:
    ///   - manifestID: 目标清单 ID。
    ///   - date: 撤销时间。
    ///   - reason: 撤销原因说明。
    public func revokeAll(
        forManifestID manifestID: UUID,
        at date: Date = Date(),
        reason: String = "清单已变更或取消"
    ) {
        for (key, var record) in records where record.token.manifestID == manifestID {
            record.isRevoked = true
            record.revokedAt = date
            record.revocationReason = reason
            records[key] = record
        }
    }

    /// 查询指定授权令牌在权威容器内是否处于已撤销状态。
    public func isRevoked(authorizationID: UUID) -> Bool {
        records[authorizationID]?.isRevoked ?? true
    }

    /// 向权威容器核验授权令牌对指定清单内单个条目是否仍然有效。
    /// - Parameters:
    ///   - authorization: 调用方持有的授权令牌句柄。
    ///   - itemID: 待核验的清单条目 ID。
    ///   - manifest: 当前待核验的不可变清单。
    ///   - now: 当前时钟时间（用于判断是否过期）。
    public func validate(
        authorization: DeletionAuthorization,
        for itemID: UUID,
        in manifest: OperationManifest,
        now: Date = Date()
    ) throws {
        let fallbackPath = "<item:\(itemID.uuidString)>"

        guard let record = records[authorization.id] else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "授权令牌未在共享权威状态库中登记，拒绝放行"
            )
        }

        guard !record.isRevoked else {
            throw SpaceGuardError.cancelled
        }

        guard now < record.token.expiresAt, now < authorization.expiresAt else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "删除授权已过期，请重新确认"
            )
        }

        guard record.token.manifestID == manifest.id, authorization.manifestID == manifest.id else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "授权绑定的清单 ID 与当前清单不一致"
            )
        }

        let currentFingerprint = manifest.fingerprint
        guard record.token.manifestFingerprint == currentFingerprint,
              authorization.manifestFingerprint == currentFingerprint else {
            throw SpaceGuardError.toctouMismatch(
                path: fallbackPath,
                reason: "清单内容或指纹已发生变更，旧授权已失效，请重新确认"
            )
        }

        guard record.token.authorizedItemIDs.contains(itemID),
              authorization.authorizedItemIDs.contains(itemID) else {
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

        guard item.identity.isConfirmed else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "清单条目的卷或文件节点身份未确认（零身份占位），拒绝放行"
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
            confirmation: record.token.confirmation,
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

        guard confirmation.isR1Confirmed else {
            throw SpaceGuardError.riskLevelBlocked(
                path: scopePath,
                riskLevel: maxRisk
            )
        }

        let requiresR2 = items.contains { $0.riskLevel == .r2 || $0.riskLevel == .r3 }
        if requiresR2, !confirmation.isR2ExplicitlyConfirmed {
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
            guard confirmation.isR3ExtraConfirmed,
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
