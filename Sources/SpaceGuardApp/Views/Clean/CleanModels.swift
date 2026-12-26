import Foundation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardRules

/// 清理候选的规则类别（对应规则引擎三大类别及未匹配项）。
public enum CleanCandidateCategory: String, Sendable, CaseIterable, Identifiable, Hashable {
    /// 缓存与可再生构建产物
    case cache
    /// 用户数据（需更谨慎确认）
    case userData
    /// 系统/应用维护数据
    case maintenance
    /// 未命中任何规则的条目
    case unmatched

    public var id: String { rawValue }

    /// 界面展示的中文类别名称。
    public var displayName: String {
        switch self {
        case .cache:
            return "缓存"
        case .userData:
            return "用户数据"
        case .maintenance:
            return "维护"
        case .unmatched:
            return "未命中规则"
        }
    }

    /// 供筛选器使用的中文标签（全部 + 各类别）。
    public static func category(from classification: RuleClassification) -> CleanCandidateCategory {
        guard let firstRule = classification.matches.first?.rule else {
            return .unmatched
        }
        switch firstRule.category {
        case .cache:
            return .cache
        case .userData:
            return .userData
        case .maintenance:
            return .maintenance
        }
    }
}

/// 清理候选视图中的单条候选展示与安全门禁模型。
///
/// 本模型将扫描/规则分类结果与硬编码 Denylist 护栏收敛为单一状态，
/// 严格禁止选中 R0/R4、Denylist 命中项、未确认身份或非 `.candidate` 裁决条目。
public struct CleanCandidateItem: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let identity: FileIdentity
    public let canonicalPath: String
    public let resolvedPath: String?
    public let fileType: FileEntryType
    public let logicalBytes: Int64
    public let estimatedReclaimableBytes: Int64?
    public let modifiedAt: Date?
    public let category: CleanCandidateCategory
    public let ruleID: String?
    public let ruleTitle: String?
    public let classification: RuleClassification
    public let denylistMatch: DenylistMatch?
    public let effectiveRisk: RiskLevel
    public let isUncertaintyFlagged: Bool
    public let isSelectable: Bool
    public let selectionDisabledReason: String?
    public var isSelected: Bool

    /// 从基础候选与规则分类结果构建受门禁约束的界面候选条目。
    public init(
        candidate: DeletionCandidate,
        classification: RuleClassification,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        ruleTitle: String? = nil
    ) {
        self.id = candidate.id
        self.identity = candidate.identity
        self.canonicalPath = candidate.canonicalPath
        self.resolvedPath = candidate.resolvedPath
        self.fileType = candidate.fileType
        self.logicalBytes = candidate.logicalBytes
        self.estimatedReclaimableBytes = candidate.estimatedReclaimableBytes
        self.modifiedAt = candidate.modifiedAt
        self.category = CleanCandidateCategory.category(from: classification)
        self.ruleID = candidate.ruleID ?? classification.matches.first?.rule.id
        self.ruleTitle = ruleTitle
        self.classification = classification

        let isDir = candidate.fileType != .regularFile
        let explicitMatch = denylist.match(path: candidate.canonicalPath, isDirectory: isDir)
            ?? candidate.resolvedPath.flatMap { denylist.match(path: $0, isDirectory: isDir) }
            ?? classification.protection
        self.denylistMatch = explicitMatch

        let computedRisk: RiskLevel
        if explicitMatch != nil
            || candidate.riskLevel == .r4
            || classification.effectiveRisk == .r4
            || classification.disposition == .protected {
            computedRisk = .r4
        } else if candidate.riskLevel == .r0
            || classification.effectiveRisk == .r0
            || classification.disposition == .readOnly {
            computedRisk = .r0
        } else {
            computedRisk = candidate.riskLevel.elevated(to: classification.effectiveRisk ?? candidate.riskLevel)
        }
        self.effectiveRisk = computedRisk

        let uncertain = candidate.isUncertaintyFlagged || classification.disposition == .needsEvidence
        self.isUncertaintyFlagged = uncertain

        let disabledReason = Self.computeDisabledReason(
            identity: candidate.identity,
            denylistMatch: explicitMatch,
            effectiveRisk: computedRisk,
            classification: classification,
            isUncertain: uncertain
        )
        self.selectionDisabledReason = disabledReason
        let canSelect = disabledReason == nil
        self.isSelectable = canSelect

        // 严格遵循安全默认值：仅在合法、非不确定且 R1 默认建议时才允许初始勾选，其余一律不选。
        let allowInitialSelection = canSelect
            && !uncertain
            && computedRisk.allowsDefaultSelection
            && classification.defaultSelected
            && candidate.isSelected
        self.isSelected = allowInitialSelection
    }

    /// 转换为不可变清单构建所需的 `DeletionCandidate`。
    public func makeDeletionCandidate() -> DeletionCandidate {
        DeletionCandidate(
            id: id,
            identity: identity,
            canonicalPath: canonicalPath,
            resolvedPath: resolvedPath,
            fileType: fileType,
            logicalBytes: logicalBytes,
            estimatedReclaimableBytes: estimatedReclaimableBytes,
            modifiedAt: modifiedAt,
            riskLevel: effectiveRisk,
            ruleID: ruleID,
            isSelected: isSelectable && isSelected,
            isUncertaintyFlagged: isUncertaintyFlagged
        )
    }

    private static func computeDisabledReason(
        identity: FileIdentity,
        denylistMatch: DenylistMatch?,
        effectiveRisk: RiskLevel,
        classification: RuleClassification,
        isUncertain: Bool
    ) -> String? {
        if let denylistMatch {
            return "硬编码保护：\(denylistMatch.reason)（\(denylistMatch.matchedRule)）"
        }
        if effectiveRisk == .r0 {
            return "R0 只读事实对象，系统强制禁止删除"
        }
        if effectiveRisk == .r4 {
            return "R4 系统保护或核心数据对象，系统强制禁止删除"
        }
        if identity.volumeID == 0 || identity.fileID == 0 {
            return "文件底层身份（volumeID/fileID）未确认，禁止纳入删除清单"
        }
        switch classification.disposition {
        case .candidate:
            return isUncertain ? "候选证据不足，暂不可清理" : nil
        case .protected:
            return reasonSummary(for: classification.reasons, fallback: "受保护对象，禁止清理")
        case .readOnly:
            return reasonSummary(for: classification.reasons, fallback: "只读保护规则，仅作展示不可清理")
        case .unmatched:
            return reasonSummary(for: classification.reasons, fallback: "未命中有效清理规则，禁止清理")
        case .needsEvidence:
            return reasonSummary(for: classification.reasons, fallback: "缺少完整安全证据，暂不可清理")
        }
    }

    private static func reasonSummary(for reasons: [RuleDecisionReason], fallback: String) -> String {
        guard !reasons.isEmpty else { return fallback }
        let labels = reasons.map { reason -> String in
            switch reason {
            case .invalidPath:
                return "路径非法"
            case .denylist:
                return "命中 Denylist"
            case .protectedRisk:
                return "风险等级不可删"
            case .readOnlyRule:
                return "规则声明为只读"
            case .protectedPermission:
                return "权限不足或受保护"
            case .cloudPlaceholder:
                return "iCloud 云占位文件受保护"
            case .sharedOwnership:
                return "存在共享归属冲突"
            case .incompleteCoverage:
                return "扫描覆盖不完整"
            case .permissionUnconfirmed:
                return "权限状态未确认"
            case .residencyUnknown:
                return "本地驻留状态未知"
            case .pathUnconfirmed:
                return "真实路径未确认"
            case .fileTypeUnconfirmed:
                return "文件类型未确认"
            case .regenerationUnconfirmed:
                return "可再生性未确认"
            case .ownershipUnconfirmed:
                return "归属未确认"
            case .ruleDisagreement:
                return "多规则结论冲突"
            case .outsideKnownCacheLocation:
                return "超出已知安全缓存目录范围"
            }
        }
        return labels.joined(separator: "；")
    }
}

/// `#22` 开发工程与 Git Worktree 候选在清理视图中的集成状态。
public enum DevCleanupSectionState: Sendable, Equatable {
    /// `#22` 发现模块尚未就绪或未接入时显式显示未启用，不阻塞通用清理视图
    case unavailable(reason: String)
    /// 已就绪并加载的只读工程发现报告（候选默认全部不选，仅供审阅）
    case loaded(DevDiscoveryReport)
}

/// OTA 规则包当前版本与可回滚状态快照。
public struct OTAStatusSnapshot: Sendable, Equatable {
    /// 当前生效的 OTA 版本号；`nil` 表示当前使用 `local + builtin` 基线
    public let activeVersion: String?
    /// 持久化档案中可用的历史回滚版本号栈
    public let rollbackVersions: [String]
    /// 是否因档案损坏或校验异常被锁定等待恢复
    public let isPausedForRecovery: Bool
    /// 档案锁定原因（未锁定时为 `nil`）
    public let lockReason: String?
    /// 是否已启用周期性自动检查（默认 `false`）
    public let isAutomaticCheckEnabled: Bool
    /// 当前控制器是否支持手动在线同步检查
    public let supportsManualSync: Bool
    /// 最近一次实际发起拉取尝试的时间
    public let lastCheckAttemptAt: Date?
    /// 最近一次成功更新激活的时间
    public let lastSuccessAt: Date?
    /// 最近一次同步检查失败原因
    public let lastSyncErrorMessage: String?
    /// 最近一次同步或恢复操作的简明中文摘要
    public let lastSyncOutcomeSummary: String?

    public init(
        activeVersion: String? = nil,
        rollbackVersions: [String] = [],
        isPausedForRecovery: Bool = false,
        lockReason: String? = nil,
        isAutomaticCheckEnabled: Bool = false,
        supportsManualSync: Bool = false,
        lastCheckAttemptAt: Date? = nil,
        lastSuccessAt: Date? = nil,
        lastSyncErrorMessage: String? = nil,
        lastSyncOutcomeSummary: String? = nil
    ) {
        self.activeVersion = activeVersion
        self.rollbackVersions = rollbackVersions
        self.isPausedForRecovery = isPausedForRecovery
        self.lockReason = lockReason
        self.isAutomaticCheckEnabled = isAutomaticCheckEnabled
        self.supportsManualSync = supportsManualSync
        self.lastCheckAttemptAt = lastCheckAttemptAt
        self.lastSuccessAt = lastSuccessAt
        self.lastSyncErrorMessage = lastSyncErrorMessage
        self.lastSyncOutcomeSummary = lastSyncOutcomeSummary
    }

    /// 供界面展示的当前规则包版本文案。
    public var displayVersionText: String {
        if let activeVersion, !activeVersion.isEmpty {
            return "OTA \(activeVersion)"
        }
        return "内置基线（未启用 OTA）"
    }
}

/// 避免与同名入口结构体 `SpaceGuardApp` 消歧的清理 OTA 快照别名。
public typealias CleanOTAStatusSnapshot = OTAStatusSnapshot

/// 清理视图依赖的 OTA 规则包查询、同步、恢复与回滚控制协议。
public protocol OTARulePackControlling: Sendable {
    func loadStatus() async -> OTAStatusSnapshot
    func rollbackToPrevious() async throws -> OTAStatusSnapshot
    func rollback(to version: String) async throws -> OTAStatusSnapshot
    func checkForUpdatesManually() async throws -> OTAStatusSnapshot
    func setAutomaticCheckEnabled(_ enabled: Bool) async throws -> OTAStatusSnapshot
    func recoverLockedArchiveToBaseline(
        trustedMinimumPublishedAt: Date?,
        expectedLockReason: String?
    ) async throws -> OTAStatusSnapshot
}

public extension OTARulePackControlling {
    /// Fail-closed 默认实现：未接入在线同步协调器的控制器拒绝手动检查更新。
    func checkForUpdatesManually() async throws -> OTAStatusSnapshot {
        throw SpaceGuardError.invalidRulePack(reason: "当前 OTA 控制器未接入在线同步协调器")
    }

    /// Fail-closed 默认实现：未接入在线同步协调器的控制器拒绝修改自动检查策略。
    func setAutomaticCheckEnabled(_ enabled: Bool) async throws -> OTAStatusSnapshot {
        _ = enabled
        throw SpaceGuardError.invalidRulePack(reason: "当前 OTA 控制器不支持切换自动检查策略")
    }

    /// Fail-closed 默认实现：未接入可信恢复入口的控制器拒绝重置锁定档案。
    func recoverLockedArchiveToBaseline(
        trustedMinimumPublishedAt: Date?,
        expectedLockReason: String?
    ) async throws -> OTAStatusSnapshot {
        _ = trustedMinimumPublishedAt
        _ = expectedLockReason
        throw SpaceGuardError.invalidRulePack(reason: "当前 OTA 控制器不支持受控档案恢复")
    }
}

private func verifyAuthoritativeLockedArchive(
    manager: OTAManagerActor,
    expectedLockReason: String?
) async throws {
    let live = await manager.currentStatusSnapshot()
    guard live.isArchiveLocked else {
        throw SpaceGuardError.invalidRulePack(reason: "目标 OTA 档案当前未处于锁定状态，拒绝执行恢复")
    }
    if let expectedLockReason, live.lockReason != expectedLockReason {
        throw SpaceGuardError.invalidRulePack(reason: "目标 OTA 档案锁定原因已发生变化，请刷新并重新确认")
    }
}

/// 基于真实 `OTAManagerActor` 的适配器实现（仅本地回滚与可信档案恢复；不支持在线同步）。
public struct OTAManagerAdapter: OTARulePackControlling, Sendable {
    private let manager: OTAManagerActor

    public init(manager: OTAManagerActor) {
        self.manager = manager
    }

    public func loadStatus() async -> OTAStatusSnapshot {
        await currentSnapshot()
    }

    public func rollbackToPrevious() async throws -> OTAStatusSnapshot {
        _ = try await manager.rollbackToPrevious()
        return await currentSnapshot()
    }

    public func rollback(to version: String) async throws -> OTAStatusSnapshot {
        try await manager.rollback(to: version)
        return await currentSnapshot()
    }

    public func recoverLockedArchiveToBaseline(
        trustedMinimumPublishedAt: Date?,
        expectedLockReason: String?
    ) async throws -> OTAStatusSnapshot {
        try await verifyAuthoritativeLockedArchive(manager: manager, expectedLockReason: expectedLockReason)
        _ = try await manager.recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: trustedMinimumPublishedAt)
        return await currentSnapshot(lastSyncOutcomeSummary: "已备份损坏档案并恢复至内置基线")
    }

    private func currentSnapshot(lastSyncOutcomeSummary: String? = nil) async -> OTAStatusSnapshot {
        let snap = await manager.currentStatusSnapshot()
        return OTAStatusSnapshot(
            activeVersion: snap.activeVersion,
            rollbackVersions: snap.availableRollbackVersions,
            isPausedForRecovery: snap.isArchiveLocked,
            lockReason: snap.lockReason,
            isAutomaticCheckEnabled: false,
            supportsManualSync: false,
            lastSyncOutcomeSummary: lastSyncOutcomeSummary
        )
    }
}

/// 基于单一权威 `OTAManagerActor` 派生的完整控制适配器：
/// 内部由同一 `manager` 构造 `OTASyncCoordinator`，确保状态展示、手动同步、回滚与锁定档案恢复作用于同一权威档案实例。
public struct OTASyncCoordinatorAdapter: OTARulePackControlling, Sendable {
    private let coordinator: OTASyncCoordinator

    /// 由单一 `OTAManagerActor` 派生同步协调器，全部状态切换均经协调器单飞互斥调度，杜绝绕过。
    public init(
        manager: OTAManagerActor,
        policy: OTASyncPolicy? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.coordinator = OTASyncCoordinator(manager: manager, policy: policy, clock: clock)
    }

    public func loadStatus() async -> OTAStatusSnapshot {
        await currentSnapshot()
    }

    public func checkForUpdatesManually() async throws -> OTAStatusSnapshot {
        let outcome = try await coordinator.checkForUpdates(trigger: .manual)
        switch outcome {
        case let .updated(version):
            return await currentSnapshot(lastSyncOutcomeSummary: "已更新并免重启激活 OTA \(version)")
        case let .skippedLocked(reason):
            throw SpaceGuardError.invalidRulePack(
                reason: reason ?? "OTA 档案处于锁定待恢复状态，拒绝拉取更新"
            )
        case let .failed(reason):
            throw SpaceGuardError.invalidRulePack(reason: reason)
        case .skippedDisabled:
            return await currentSnapshot(lastSyncOutcomeSummary: "已跳过检查：自动检查未开启")
        case let .skippedCooldown(nextAllowedAt):
            return await currentSnapshot(lastSyncOutcomeSummary: "已跳过检查：尚在冷却期（至 \(nextAllowedAt.ISO8601Format())）")
        }
    }

    public func setAutomaticCheckEnabled(_ enabled: Bool) async throws -> OTAStatusSnapshot {
        let current = await coordinator.status()
        let newPolicy = try OTASyncPolicy(
            isAutomaticCheckEnabled: enabled,
            minimumCheckInterval: current.policy.minimumCheckInterval
        )
        await coordinator.updatePolicy(newPolicy)
        let summary = enabled ? "已开启周期性自动检查" : "已关闭周期性自动检查"
        return await currentSnapshot(lastSyncOutcomeSummary: summary)
    }

    public func rollbackToPrevious() async throws -> OTAStatusSnapshot {
        let version = try await coordinator.rollbackToPrevious()
        let summary = version.map { "已回滚至 OTA \($0)" } ?? "已回滚至内置基线"
        return await currentSnapshot(lastSyncOutcomeSummary: summary)
    }

    public func rollback(to version: String) async throws -> OTAStatusSnapshot {
        try await coordinator.rollback(to: version)
        return await currentSnapshot(lastSyncOutcomeSummary: "已回滚至 OTA \(version)")
    }

    public func recoverLockedArchiveToBaseline(
        trustedMinimumPublishedAt: Date?,
        expectedLockReason: String?
    ) async throws -> OTAStatusSnapshot {
        _ = try await coordinator.recoverLockedArchiveToBaseline(
            trustedMinimumPublishedAt: trustedMinimumPublishedAt,
            expectedLockReason: expectedLockReason
        )
        return await currentSnapshot(lastSyncOutcomeSummary: "已备份损坏档案并恢复至内置基线")
    }

    private func currentSnapshot(lastSyncOutcomeSummary: String? = nil) async -> OTAStatusSnapshot {
        let syncStatus = await coordinator.status()
        let managerSnap = syncStatus.managerSnapshot
        return OTAStatusSnapshot(
            activeVersion: managerSnap.activeVersion,
            rollbackVersions: managerSnap.availableRollbackVersions,
            isPausedForRecovery: managerSnap.isArchiveLocked,
            lockReason: managerSnap.lockReason,
            isAutomaticCheckEnabled: syncStatus.policy.isAutomaticCheckEnabled,
            supportsManualSync: true,
            lastCheckAttemptAt: syncStatus.lastCheckAttemptAt,
            lastSuccessAt: syncStatus.lastSuccessAt,
            lastSyncErrorMessage: syncStatus.lastErrorMessage,
            lastSyncOutcomeSummary: lastSyncOutcomeSummary
        )
    }
}
