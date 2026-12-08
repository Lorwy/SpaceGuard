import Foundation
import SpaceGuardCore

/// 执行前只读实时观测快照。
///
/// 在核心契约 `ConfirmedTargetSnapshot`（`resolvedPath`、`observedIdentity`、`observedFileType`）基础上，
/// 补充可选的实时逻辑字节数与修改时间（`mtime`），供只读执行前校验器执行更严格的 TOCTOU 漂移复核。
public struct LiveTargetObservation: Sendable, Hashable {
    /// 核心实测快照（真实解析路径、卷/inode 身份、条目类型）
    public let targetSnapshot: ConfirmedTargetSnapshot

    /// 实时 `lstat` 观测到的逻辑字节大小（若可观测）
    public let observedLogicalBytes: Int64?

    /// 实时 `lstat` 观测到的修改时间（`mtime`，若可观测）
    public let observedModifiedAt: Date?

    /// 创建执行前只读实时观测快照。
    public init(
        targetSnapshot: ConfirmedTargetSnapshot,
        observedLogicalBytes: Int64? = nil,
        observedModifiedAt: Date? = nil
    ) {
        self.targetSnapshot = targetSnapshot
        self.observedLogicalBytes = observedLogicalBytes
        self.observedModifiedAt = observedModifiedAt
    }

    /// 便捷构造：直接传入全部观测字段。
    public init(
        resolvedPath: String?,
        observedIdentity: FileIdentity?,
        observedFileType: FileEntryType?,
        observedLogicalBytes: Int64? = nil,
        observedModifiedAt: Date? = nil
    ) {
        self.targetSnapshot = ConfirmedTargetSnapshot(
            resolvedPath: resolvedPath,
            observedIdentity: observedIdentity,
            observedFileType: observedFileType
        )
        self.observedLogicalBytes = observedLogicalBytes
        self.observedModifiedAt = observedModifiedAt
    }
}

/// 只读实时目标探针协议。
///
/// 仅用于向 `PreflightVerifier` 提供目标当前状态的只读观测（如测试注入夹具或 `ISSUE-21` 执行器的 `lstat`/`realpath` 只读采样）；
/// 实现者**严禁**在探针中执行任何删除、移动、写入或提权操作。
public protocol ReadOnlyTargetProbing: Sendable {
    /// 对指定清单条目执行只读状态采样。
    /// - Parameter item: 不可变清单中的目标条目。
    /// - Returns: 实时观测快照；若目标不存在或无法观测则返回 `nil`。
    func probe(item: OperationManifestItem) throws -> LiveTargetObservation?
}

/// 静态预检阶段输出报告（仅代表词法与策略预检通过，**不代表可执行删除**）。
public struct StaticPreflightReport: Sendable, Hashable {
    /// 清单唯一标识
    public let manifestID: UUID

    /// 清单不可变指纹
    public let manifestFingerprint: String

    /// 通过静态预检的条目数量
    public let validatedItemCount: Int

    /// 清单内最高风险等级（空清单为 `nil`）
    public let highestRiskLevel: RiskLevel?

    /// 创建静态预检报告。
    public init(
        manifestID: UUID,
        manifestFingerprint: String,
        validatedItemCount: Int,
        highestRiskLevel: RiskLevel?
    ) {
        self.manifestID = manifestID
        self.manifestFingerprint = manifestFingerprint
        self.validatedItemCount = validatedItemCount
        self.highestRiskLevel = highestRiskLevel
    }
}

/// 只读执行前校验通过后签发的执行许可值对象（供后续 `ISSUE-21` 真实废纸篓适配器消费）。
///
/// 本对象仅表示“已完成只读校验”，`PreflightVerifier` 本身绝不产生任何磁盘副作用。
public struct VerifiedExecutionPermit: Sendable, Hashable {
    /// 绑定的清单 ID
    public let manifestID: UUID

    /// 绑定的清单指纹
    public let manifestFingerprint: String

    /// 绑定的授权令牌 ID
    public let authorizationID: UUID

    /// 已通过核验的目标条目 ID
    public let itemID: UUID

    /// 规范化原始路径
    public let canonicalPath: String

    /// 经实时探针确认且通过 Denylist 复核的真实解析路径
    public let resolvedPath: String

    /// 确认一致的文件系统底层身份
    public let identity: FileIdentity

    /// 确认一致的文件系统条目类型
    public let fileType: FileEntryType

    /// 校验完成时间
    public let verifiedAt: Date

    /// 创建只读执行前校验许可。
    public init(
        manifestID: UUID,
        manifestFingerprint: String,
        authorizationID: UUID,
        itemID: UUID,
        canonicalPath: String,
        resolvedPath: String,
        identity: FileIdentity,
        fileType: FileEntryType,
        verifiedAt: Date
    ) {
        self.manifestID = manifestID
        self.manifestFingerprint = manifestFingerprint
        self.authorizationID = authorizationID
        self.itemID = itemID
        self.canonicalPath = canonicalPath
        self.resolvedPath = resolvedPath
        self.identity = identity
        self.fileType = fileType
        self.verifiedAt = verifiedAt
    }
}

/// 三阶段职责分离的只读执行前校验器：
/// 1. 阶段一（`staticPreflight`）：对不可变清单执行词法路径、Denylist 子树相交、风险等级与身份/ID 唯一性静态预检；
/// 2. 阶段二（`verifyBeforeExecution`）：校验授权令牌绑定、有效期与取消状态，并结合实时观测快照核验卷/inode、路径、类型、大小与修改时间无漂移；
/// 3. 阶段三（真实副作用隔离）：本校验器全程保持**纯只读**，绝不调用废纸篓、绝不修改磁盘内容、绝不申请提权；真实删除与撤销由后续 `ISSUE-21` 执行器负责。
public struct PreflightVerifier: Sendable {
    /// 创建只读执行前校验器。
    public init() {}

    /// 阶段一：静态清单预检（词法规范化、Denylist 与受保护子树相交、R0/R4 阻断、ID/身份/路径唯一性校验）。
    /// - Parameters:
    ///   - manifest: 待预检的不可变清单。
    ///   - denylist: 硬编码 Denylist 实例。
    /// - Returns: 静态预检通过报告（不构成执行许可）。
    public func staticPreflight(
        manifest: OperationManifest,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws -> StaticPreflightReport {
        try manifest.preflightValidate(denylist: denylist)

        var seenIdentities = Set<FileIdentity>()
        var seenPaths = Set<String>()

        for item in manifest.items {
            guard let normalizedPath = denylist.normalizePath(item.canonicalPath) else {
                throw SpaceGuardError.invalidPath(
                    path: item.canonicalPath,
                    reason: "清单条目路径非法或无法规范化"
                )
            }
            guard seenIdentities.insert(item.identity).inserted else {
                throw SpaceGuardError.toctouMismatch(
                    path: normalizedPath,
                    reason: "清单内存在重复文件身份: \(item.identity.volumeID):\(item.identity.fileID)"
                )
            }
            guard seenPaths.insert(normalizedPath.lowercased()).inserted else {
                throw SpaceGuardError.toctouMismatch(
                    path: normalizedPath,
                    reason: "清单内存在重复规范化路径: \(normalizedPath)"
                )
            }
        }

        return StaticPreflightReport(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            validatedItemCount: manifest.items.count,
            highestRiskLevel: manifest.items.map(\.riskLevel).max()
        )
    }

    /// 阶段二：只读执行前实时核验（使用调用方或执行器传入的 `LiveTargetObservation`）。
    /// - Parameters:
    ///   - manifest: 不可变事务清单。
    ///   - authorization: 与清单强绑定的删除授权令牌。
    ///   - itemID: 待核验的清单条目唯一 ID。
    ///   - liveObservation: 实时只读观测快照；任一关键字段缺失或发生漂移均 Fail-Closed 拒绝。
    ///   - denylist: 硬编码 Denylist 实例。
    ///   - now: 当前时间（用于校验授权有效期）。
    /// - Returns: 只读 `VerifiedExecutionPermit`（仅表示通过执行前校验，不触发任何磁盘操作）。
    public func verifyBeforeExecution(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        itemID: UUID,
        liveObservation: LiveTargetObservation?,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        now: Date = Date()
    ) throws -> VerifiedExecutionPermit {
        // 1. 校验授权令牌与清单绑定、指纹一致、未过期、未取消且风险确认充分
        try authorization.validate(for: itemID, in: manifest, now: now)

        // 2. 执行核心契约级前置条件核验（条目存在且唯一、非 R0/R4、卷/inode 与文件类型一致、双路径 Denylist 复核）
        try manifest.verifyExecutionPreconditions(
            forItemID: itemID,
            snapshot: liveObservation?.targetSnapshot,
            denylist: denylist
        )

        guard let item = manifest.items.first(where: { $0.id == itemID }),
              let observation = liveObservation,
              let resolvedPath = observation.targetSnapshot.resolvedPath,
              let observedIdentity = observation.targetSnapshot.observedIdentity,
              let observedFileType = observation.targetSnapshot.observedFileType else {
            throw SpaceGuardError.toctouMismatch(
                path: "<item:\(itemID.uuidString)>",
                reason: "实时观测信息不完整，拒绝放行"
            )
        }

        // 3. 额外校验逻辑字节大小与修改时间（mtime）是否发生 TOCTOU 漂移
        if let observedLogicalBytes = observation.observedLogicalBytes,
           observedLogicalBytes != item.logicalBytes {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "目标逻辑字节大小发生变更（清单记录 \(item.logicalBytes)，实测 \(observedLogicalBytes)）"
            )
        }

        if let recordedModifiedAt = item.modifiedAt,
           let observedModifiedAt = observation.observedModifiedAt,
           abs(observedModifiedAt.timeIntervalSince(recordedModifiedAt)) > 0.001 {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "目标修改时间（mtime）发生变更"
            )
        }

        return VerifiedExecutionPermit(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            authorizationID: authorization.id,
            itemID: item.id,
            canonicalPath: item.canonicalPath,
            resolvedPath: resolvedPath,
            identity: observedIdentity,
            fileType: observedFileType,
            verifiedAt: now
        )
    }

    /// 阶段二便捷重载：直接接收核心 `ConfirmedTargetSnapshot`。
    public func verifyBeforeExecution(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        itemID: UUID,
        liveSnapshot: ConfirmedTargetSnapshot?,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        now: Date = Date()
    ) throws -> VerifiedExecutionPermit {
        let observation = liveSnapshot.map { LiveTargetObservation(targetSnapshot: $0) }
        return try verifyBeforeExecution(
            manifest: manifest,
            authorization: authorization,
            itemID: itemID,
            liveObservation: observation,
            denylist: denylist,
            now: now
        )
    }

    /// 阶段二便捷重载：通过只读探针 `ReadOnlyTargetProbing` 采样后执行校验。
    public func verifyBeforeExecution(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        itemID: UUID,
        probe: any ReadOnlyTargetProbing,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        now: Date = Date()
    ) throws -> VerifiedExecutionPermit {
        // 先校验授权与条目存在性，未通过前绝不触发探针调用
        try authorization.validate(for: itemID, in: manifest, now: now)

        guard let item = manifest.items.first(where: { $0.id == itemID }) else {
            throw SpaceGuardError.toctouMismatch(
                path: "<unregistered:\(itemID.uuidString)>",
                reason: "目标条目未在当前不可变清单中登记"
            )
        }

        let observation = try probe.probe(item: item)
        return try verifyBeforeExecution(
            manifest: manifest,
            authorization: authorization,
            itemID: itemID,
            liveObservation: observation,
            denylist: denylist,
            now: now
        )
    }
}
