import Foundation
import SpaceGuardCore

/// OTA 更新检查触发来源。
public enum OTASyncTrigger: String, Sendable, Equatable {
    /// 用户显式点击或命令触发的手动检查（不受自动开关与冷却期拦截）
    case manual
    /// 宿主定时/周期调度触发（受 `isAutomaticCheckEnabled` 与 `minimumCheckInterval` 严格节流）
    case scheduled
}

/// OTA 更新调度策略（默认关闭自动检查，杜绝未授权后台联网）。
public struct OTASyncPolicy: Sendable, Equatable {
    /// 是否允许周期调度触发自动检查（默认 `false`）
    public let isAutomaticCheckEnabled: Bool

    /// 周期调度的最小冷却间隔（秒，默认 `3600`）
    public let minimumCheckInterval: TimeInterval

    /// 创建并校验 OTA 调度策略。
    public init(
        isAutomaticCheckEnabled: Bool = false,
        minimumCheckInterval: TimeInterval = 3600
    ) throws {
        guard minimumCheckInterval.isFinite, minimumCheckInterval >= 0 else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 最小检查冷却间隔必须为非负有限数值")
        }
        self.isAutomaticCheckEnabled = isAutomaticCheckEnabled
        self.minimumCheckInterval = minimumCheckInterval
    }
}

/// 单次 OTA 同步调度执行结果。
public enum OTASyncOutcome: Sendable, Equatable {
    /// 自动检查已关闭，跳过本次定时触发（零网络请求）
    case skippedDisabled
    /// 尚在冷却期内，跳过本次定时触发（零网络请求）
    case skippedCooldown(nextAllowedAt: Date)
    /// 持久化档案处于锁定待恢复状态，跳过更新拉取（零网络请求）
    case skippedLocked(reason: String?)
    /// 成功完成验签并免重启激活指定版本
    case updated(packVersion: String)
    /// 本次拉取或验签失败（既有激活规则包与档案保持不变）
    case failed(reason: String)
}

/// OTA 宿主调度器只读状态快照。
public struct OTASyncStatus: Sendable, Equatable {
    /// 当前调度策略
    public let policy: OTASyncPolicy
    /// 是否正在执行单飞检查
    public let isChecking: Bool
    /// 最近一次实际发起拉取尝试的时间
    public let lastCheckAttemptAt: Date?
    /// 最近一次成功更新激活的时间
    public let lastSuccessAt: Date?
    /// 最近一次检查失败原因（成功时清零）
    public let lastErrorMessage: String?
    /// 底层管理器快照
    public let managerSnapshot: OTAStatusSnapshot

    /// 创建调度器状态快照。
    public init(
        policy: OTASyncPolicy,
        isChecking: Bool,
        lastCheckAttemptAt: Date?,
        lastSuccessAt: Date?,
        lastErrorMessage: String?,
        managerSnapshot: OTAStatusSnapshot
    ) {
        self.policy = policy
        self.isChecking = isChecking
        self.lastCheckAttemptAt = lastCheckAttemptAt
        self.lastSuccessAt = lastSuccessAt
        self.lastErrorMessage = lastErrorMessage
        self.managerSnapshot = managerSnapshot
    }
}

/// 宿主在线 OTA 更新显式调度协调器：
/// - 默认关闭后台自动触发（`OTASyncPolicy.isAutomaticCheckEnabled == false`）；
/// - 强制单飞互斥（拒绝并发重入）、冷却节流（防止频繁轮询）及档案锁定短路；
/// - 失败时保留既有已激活版本并记录诊断原因，绝不崩溃或清空本地基线。
public actor OTASyncCoordinator {
    private let manager: OTAManagerActor
    private let clock: @Sendable () -> Date
    private let afterSnapshotSuspendHook: (@Sendable () async -> Void)?

    private var policy: OTASyncPolicy
    private var isChecking = false
    private var lastCheckAttemptAt: Date?
    private var lastSuccessAt: Date?
    private var lastErrorMessage: String?

    /// 创建 OTA 调度协调器（默认策略为关闭自动检查）。
    public init(
        manager: OTAManagerActor,
        policy: OTASyncPolicy? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.manager = manager
        self.policy = policy ?? OTASyncPolicy(uncheckedAutomatic: false, minimumCheckInterval: 3600)
        self.clock = clock
        self.afterSnapshotSuspendHook = nil
    }

    internal init(
        manager: OTAManagerActor,
        policy: OTASyncPolicy? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        afterSnapshotSuspendHook: (@Sendable () async -> Void)?
    ) {
        self.manager = manager
        self.policy = policy ?? OTASyncPolicy(uncheckedAutomatic: false, minimumCheckInterval: 3600)
        self.clock = clock
        self.afterSnapshotSuspendHook = afterSnapshotSuspendHook
    }

    /// 运行期更新调度策略（例如用户显式开启/关闭周期检查）。
    public func updatePolicy(_ newPolicy: OTASyncPolicy) {
        self.policy = newPolicy
    }

    /// 按触发来源执行一次受控 OTA 检查。
    /// 在首次异步挂起前即占位单飞互斥锁，并在挂起恢复后二次复核自动开关与冷却期；跳过项绝不更新 `lastCheckAttemptAt`。
    public func checkForUpdates(trigger: OTASyncTrigger) async throws -> OTASyncOutcome {
        guard !isChecking else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 更新检查或状态切换正在进行中，拒绝并发重入")
        }
        isChecking = true
        defer { isChecking = false }

        try Task.checkCancellation()

        if let preflightSkip = evaluateScheduledGate(trigger: trigger, now: clock()) {
            return preflightSkip
        }

        let snapshotBefore = await manager.currentStatusSnapshot()
        if let afterSnapshotSuspendHook {
            await afterSnapshotSuspendHook()
        }
        try Task.checkCancellation()

        let postSuspendNow = clock()
        if let postSuspendSkip = evaluateScheduledGate(trigger: trigger, now: postSuspendNow) {
            return postSuspendSkip
        }
        if snapshotBefore.isArchiveLocked {
            return .skippedLocked(reason: snapshotBefore.lockReason)
        }

        let previousCheckAttemptAt = lastCheckAttemptAt
        lastCheckAttemptAt = postSuspendNow

        do {
            let applied = try await manager.applyUpdate()
            lastSuccessAt = clock()
            lastErrorMessage = nil
            return .updated(packVersion: applied.packVersion)
        } catch is CancellationError {
            // 取消绝不污染冷却时间戳或错误状态，原样向上传播
            lastCheckAttemptAt = previousCheckAttemptAt
            throw CancellationError()
        } catch SpaceGuardError.cancelled {
            lastCheckAttemptAt = previousCheckAttemptAt
            throw CancellationError()
        } catch {
            lastErrorMessage = error.localizedDescription
            return .failed(reason: error.localizedDescription)
        }
    }

    private func evaluateScheduledGate(trigger: OTASyncTrigger, now: Date) -> OTASyncOutcome? {
        guard trigger == .scheduled else { return nil }
        if !policy.isAutomaticCheckEnabled {
            return .skippedDisabled
        }
        if let lastAttempt = lastCheckAttemptAt, policy.minimumCheckInterval > 0 {
            let nextAllowedAt = lastAttempt.addingTimeInterval(policy.minimumCheckInterval)
            if now < nextAllowedAt {
                return .skippedCooldown(nextAllowedAt: nextAllowedAt)
            }
        }
        return nil
    }

    /// 转发一键回滚至上一有效版本（或基线），纳入单飞互斥保护。
    @discardableResult
    public func rollbackToPrevious() async throws -> String? {
        try await runExclusiveMutation {
            try await manager.rollbackToPrevious()
        }
    }

    /// 转发回滚至指定已存历史版本，纳入单飞互斥保护。
    package func rollback(to targetVersion: String) async throws {
        try await runExclusiveMutation {
            try await manager.rollback(to: targetVersion)
        }
    }

    /// 经由协调器单飞互斥执行受控恢复（基线模式），核验档案锁定态与原因后解除锁定。
    @discardableResult
    package func recoverLockedArchiveToBaseline(
        trustedMinimumPublishedAt: Date?,
        expectedLockReason: String? = nil
    ) async throws -> OTARecoveryResult {
        try await runExclusiveMutation {
            try await verifyLockedArchive(expectedLockReason: expectedLockReason)
            return try await manager.recoverLockedArchiveToBaseline(
                trustedMinimumPublishedAt: trustedMinimumPublishedAt
            )
        }
    }

    /// 经由协调器单飞互斥执行受控恢复（已验签包模式），核验档案锁定态与原因后解除锁定。
    @discardableResult
    package func recoverLockedArchive(
        with payload: OTAFetchPayload,
        trustedMinimumPublishedAt: Date?,
        expectedLockReason: String? = nil
    ) async throws -> OTARecoveryResult {
        try await runExclusiveMutation {
            try await verifyLockedArchive(expectedLockReason: expectedLockReason)
            return try await manager.recoverLockedArchive(
                with: payload,
                trustedMinimumPublishedAt: trustedMinimumPublishedAt
            )
        }
    }

    private func runExclusiveMutation<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        guard !isChecking else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 更新检查或状态切换正在进行中，拒绝并发重入")
        }
        isChecking = true
        defer { isChecking = false }

        try Task.checkCancellation()

        do {
            let value = try await body()
            lastErrorMessage = nil
            return value
        } catch is CancellationError {
            throw CancellationError()
        } catch SpaceGuardError.cancelled {
            throw CancellationError()
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    private func verifyLockedArchive(expectedLockReason: String?) async throws {
        let live = await manager.currentStatusSnapshot()
        try Task.checkCancellation()
        guard live.isArchiveLocked else {
            throw SpaceGuardError.invalidRulePack(reason: "目标 OTA 档案当前未处于锁定状态，拒绝执行恢复")
        }
        if let expectedLockReason, live.lockReason != expectedLockReason {
            throw SpaceGuardError.invalidRulePack(reason: "目标 OTA 档案锁定原因已发生变化，请刷新并重新确认")
        }
    }

    /// 读取当前调度器与底层 OTA 管理器只读状态快照。
    public func status() async -> OTASyncStatus {
        let managerSnapshot = await manager.currentStatusSnapshot()
        return OTASyncStatus(
            policy: policy,
            isChecking: isChecking,
            lastCheckAttemptAt: lastCheckAttemptAt,
            lastSuccessAt: lastSuccessAt,
            lastErrorMessage: lastErrorMessage,
            managerSnapshot: managerSnapshot
        )
    }
}

private extension OTASyncPolicy {
    init(uncheckedAutomatic: Bool, minimumCheckInterval: TimeInterval) {
        self.isAutomaticCheckEnabled = uncheckedAutomatic
        self.minimumCheckInterval = minimumCheckInterval
    }
}
