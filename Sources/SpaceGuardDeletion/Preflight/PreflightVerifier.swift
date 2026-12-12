import Foundation
import SpaceGuardCore

/// 执行前只读实时观测快照。
///
/// 在核心契约 `ConfirmedTargetSnapshot`（`resolvedPath`、`observedIdentity`、`observedFileType`）基础上，
/// 必须同时提供完整的 `observedLogicalBytes` 与 `observedModifiedAt` 实时证据；任意关键字段缺失均按 Fail-Closed 拒绝。
public struct LiveTargetObservation: Sendable, Hashable {
    /// 核心实测快照（真实解析路径、卷/inode 身份、条目类型）
    public let targetSnapshot: ConfirmedTargetSnapshot

    /// 实时 `lstat` 观测到的逻辑字节大小（缺失时 Fail-Closed 拒绝）
    public let observedLogicalBytes: Int64?

    /// 实时 `lstat` 观测到的修改时间（`mtime`，缺失时 Fail-Closed 拒绝）
    public let observedModifiedAt: Date?

    /// 创建执行前只读实时观测快照。
    public init(
        targetSnapshot: ConfirmedTargetSnapshot,
        observedLogicalBytes: Int64?,
        observedModifiedAt: Date?
    ) {
        self.targetSnapshot = targetSnapshot
        self.observedLogicalBytes = observedLogicalBytes
        self.observedModifiedAt = observedModifiedAt
    }

    /// 便捷构造：传入全部观测字段。
    public init(
        resolvedPath: String?,
        observedIdentity: FileIdentity?,
        observedFileType: FileEntryType?,
        observedLogicalBytes: Int64?,
        observedModifiedAt: Date?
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

/// 只读执行前校验通过后生成的**不可执行预检证据**。
///
/// 重要安全语义边界：
/// - 本结构仅表示“在采样时刻通过了只读预检与权威授权复核”，**绝不是**可直接执行删除的许可令牌；
/// - 后续 `ISSUE-21` 真实执行器在调用废纸篓/原子文件系统操作前，仍必须独立守住原子执行与 TOCTOU 安全边界。
public struct PreflightVerificationEvidence: Sendable, Hashable {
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

    /// 确认一致的逻辑字节大小
    public let observedLogicalBytes: Int64

    /// 确认一致的修改时间
    public let observedModifiedAt: Date

    /// 采样后完成权威复核的时间戳
    public let verifiedAt: Date

    /// 创建只读预检证据（不可直接用于绕过执行器安全边界）。
    public init(
        manifestID: UUID,
        manifestFingerprint: String,
        authorizationID: UUID,
        itemID: UUID,
        canonicalPath: String,
        resolvedPath: String,
        identity: FileIdentity,
        fileType: FileEntryType,
        observedLogicalBytes: Int64,
        observedModifiedAt: Date,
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
        self.observedLogicalBytes = observedLogicalBytes
        self.observedModifiedAt = observedModifiedAt
        self.verifiedAt = verifiedAt
    }
}

/// 三阶段职责分离的只读执行前校验器：
/// 1. 阶段一（`staticPreflight`）：对不可变清单执行词法路径、Denylist 子树相交、风险等级与身份/ID 唯一性静态预检；
/// 2. 阶段二（`verifyBeforeExecution`）：向共享权威容器 `AuthorizationAuthority` 校验授权，执行完整实时采样后**再次以当前时钟向权威容器复检**，并核验全部字段无缺失、无漂移；
/// 3. 阶段三（真实副作用隔离）：本校验器全程保持**纯只读**，仅产出不可执行的 `PreflightVerificationEvidence`，绝不调用废纸篓、绝不修改磁盘内容、绝不申请提权；真实原子执行与安全边界由后续 `ISSUE-21` 独立负责。
public struct PreflightVerifier: Sendable {
    private let clock: @Sendable () -> Date

    /// 创建只读执行前校验器。
    /// - Parameter clock: 当前时间提供函数（默认 `Date.init`，测试可注入可变时钟以验证采样耗时超时）。
    public init(clock: @escaping @Sendable () -> Date = Date.init) {
        self.clock = clock
    }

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
        var normalizedPaths: [String] = []
        normalizedPaths.reserveCapacity(manifest.items.count)

        for item in manifest.items {
            guard item.identity.isConfirmed else {
                throw SpaceGuardError.toctouMismatch(
                    path: item.canonicalPath,
                    reason: "清单条目的卷或文件节点身份未确认（零身份占位），静态预检拒绝"
                )
            }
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
            normalizedPaths.append(normalizedPath)
        }

        try ManifestPathOverlapValidator.validate(normalizedPaths: normalizedPaths)

        return StaticPreflightReport(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            validatedItemCount: manifest.items.count,
            highestRiskLevel: manifest.items.map(\.riskLevel).max()
        )
    }

    /// 阶段二：通过只读探针采样并向共享权威容器完成采样前后双时钟复检，产出不可执行的只读预检证据。
    /// - Parameters:
    ///   - manifest: 不可变事务清单。
    ///   - authority: 共享权威授权状态容器（唯一真实来源）。
    ///   - authorization: 调用方持有的授权令牌句柄。
    ///   - itemID: 待核验的清单条目唯一 ID。
    ///   - probe: 只读实时目标探针。
    ///   - denylist: 硬编码 Denylist 实例。
    /// - Returns: 不可执行的只读预检证据 `PreflightVerificationEvidence`。
    public func verifyBeforeExecution(
        manifest: OperationManifest,
        authority: AuthorizationAuthority,
        authorization: DeletionAuthorization,
        itemID: UUID,
        probe: any ReadOnlyTargetProbing,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) async throws -> PreflightVerificationEvidence {
        // 1. 采样前先用当前时钟向权威容器校验授权（未通过前绝不触发探针调用）
        let preProbeNow = clock()
        try await authority.validate(authorization: authorization, for: itemID, in: manifest, now: preProbeNow)

        guard let item = manifest.items.first(where: { $0.id == itemID }) else {
            throw SpaceGuardError.toctouMismatch(
                path: "<unregistered:\(itemID.uuidString)>",
                reason: "目标条目未在当前不可变清单中登记"
            )
        }

        // 在发起只读实时采样前再次校验整张清单不存在父目录与子项重叠，拦截绕过静态预检的调用方。
        try ManifestPathOverlapValidator.validate(items: manifest.items, denylist: denylist)

        // 2. 执行只读实时采样
        let observation = try probe.probe(item: item)

        // 3. 采样完成后必须再次获取当前时钟，并向权威容器复检授权（拦截采样期间过期或并发撤销）
        let postProbeNow = clock()
        try await authority.validate(authorization: authorization, for: itemID, in: manifest, now: postProbeNow)

        // 4. 校验核心快照与全部补充观测字段完整且无漂移
        return try validateObservationCompletenessAndMatch(
            item: item,
            manifest: manifest,
            authorization: authorization,
            observation: observation,
            denylist: denylist,
            verifiedAt: postProbeNow
        )
    }

    private func validateObservationCompletenessAndMatch(
        item: OperationManifestItem,
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        observation: LiveTargetObservation?,
        denylist: HardcodedDenylist,
        verifiedAt: Date
    ) throws -> PreflightVerificationEvidence {
        try manifest.verifyExecutionPreconditions(
            forItemID: item.id,
            snapshot: observation?.targetSnapshot,
            denylist: denylist
        )

        guard let observation,
              let resolvedPath = observation.targetSnapshot.resolvedPath,
              let observedIdentity = observation.targetSnapshot.observedIdentity,
              let observedFileType = observation.targetSnapshot.observedFileType else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "实时观测核心字段缺失，拒绝通过预检"
            )
        }

        guard item.identity.isConfirmed, observedIdentity.isConfirmed else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "卷或文件节点身份未确认（零身份占位），拒绝通过预检"
            )
        }

        guard let observedLogicalBytes = observation.observedLogicalBytes else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "缺少实时逻辑字节大小观测，拒绝通过预检"
            )
        }

        guard observedLogicalBytes == item.logicalBytes else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "目标逻辑字节大小发生变更（清单记录 \(item.logicalBytes)，实测 \(observedLogicalBytes)）"
            )
        }

        guard let recordedModifiedAt = item.modifiedAt else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "清单条目缺少基准修改时间（mtime），无法完成 TOCTOU 复核"
            )
        }

        guard let observedModifiedAt = observation.observedModifiedAt else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "缺少实时修改时间（mtime）观测，拒绝通过预检"
            )
        }

        guard abs(observedModifiedAt.timeIntervalSince(recordedModifiedAt)) <= 0.001 else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "目标修改时间（mtime）发生变更"
            )
        }

        return PreflightVerificationEvidence(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            authorizationID: authorization.id,
            itemID: item.id,
            canonicalPath: item.canonicalPath,
            resolvedPath: resolvedPath,
            identity: observedIdentity,
            fileType: observedFileType,
            observedLogicalBytes: observedLogicalBytes,
            observedModifiedAt: observedModifiedAt,
            verifiedAt: verifiedAt
        )
    }
}
