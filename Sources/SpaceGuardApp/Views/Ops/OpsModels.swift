import Foundation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage

/// 空间与容量变化格式化工具：严格区分 `nil`（未知）与 `0`，绝不将未知显示为 `0`。
public enum SpaceMetricFormatter {
    /// 将可选字节数格式化为可读字符串；`nil` 一律返回 `"未知"`。
    public static func formatBytes(_ bytes: Int64?) -> String {
        guard let bytes else { return "未知" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// 将可选卷可用容量变化（释放为正，占用增加为负）格式化为带正负号的字符串；`nil` 一律返回 `"未知"`。
    public static func formatSignedDelta(_ deltaBytes: Int64?) -> String {
        guard let deltaBytes else { return "未知" }
        if deltaBytes == 0 {
            return "0 B"
        }
        let absText = ByteCountFormatter.string(fromByteCount: deltaBytes < 0 ? -deltaBytes : deltaBytes, countStyle: .file)
        return deltaBytes > 0 ? "+\(absText)" : "-\(absText)"
    }
}

/// 分层风险确认草稿（所有确认位默认 `false`，强制用户显式逐级确认）。
public struct RiskConfirmationDraft: Sendable, Equatable {
    public var isR1Confirmed: Bool = false
    public var isR2ExplicitlyConfirmed: Bool = false
    public var isR3ExtraConfirmed: Bool = false
    public var r3ConfirmationReason: String = ""

    public init(
        isR1Confirmed: Bool = false,
        isR2ExplicitlyConfirmed: Bool = false,
        isR3ExtraConfirmed: Bool = false,
        r3ConfirmationReason: String = ""
    ) {
        self.isR1Confirmed = isR1Confirmed
        self.isR2ExplicitlyConfirmed = isR2ExplicitlyConfirmed
        self.isR3ExtraConfirmed = isR3ExtraConfirmed
        self.r3ConfirmationReason = r3ConfirmationReason
    }

    /// 统计清单内各风险等级需求，决定界面必须展示并确认哪些门禁层级。
    public static func requirement(for manifest: OperationManifest) -> (hasBlockedRisk: Bool, needsR1: Bool, needsR2: Bool, r3Count: Int) {
        var hasBlocked = false
        var needsR1 = false
        var needsR2 = false
        var r3Count = 0

        for item in manifest.items {
            switch item.riskLevel {
            case .r0, .r4:
                hasBlocked = true
            case .r1:
                needsR1 = true
            case .r2:
                needsR1 = true
                needsR2 = true
            case .r3:
                needsR1 = true
                needsR2 = true
                r3Count += 1
            }
        }
        return (hasBlocked, needsR1, needsR2, r3Count)
    }

    /// 判断当前确认草稿是否已满足清单全部最高风险确认要求。
    public func isSatisfied(for manifest: OperationManifest) -> Bool {
        guard !manifest.items.isEmpty else { return false }
        let req = Self.requirement(for: manifest)
        guard !req.hasBlockedRisk else { return false }
        if req.needsR1 && !isR1Confirmed { return false }
        if req.needsR2 && !isR2ExplicitlyConfirmed { return false }
        if req.r3Count > 0 {
            let trimmed = r3ConfirmationReason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isR3ExtraConfirmed, !trimmed.isEmpty else { return false }
        }
        return true
    }

    /// 生成绑定到当前不可变清单 ID 与指纹的 `RiskConfirmation`。
    public func makeConfirmation(
        for manifest: OperationManifest,
        confirmedBy: String = "user",
        confirmedAt: Date = Date()
    ) -> RiskConfirmation {
        let req = Self.requirement(for: manifest)
        let trimmedReason = r3ConfirmationReason.trimmingCharacters(in: .whitespacesAndNewlines)
        return RiskConfirmation(
            manifest: manifest,
            isR1Confirmed: isR1Confirmed,
            isR2ExplicitlyConfirmed: isR2ExplicitlyConfirmed,
            isR3ExtraConfirmed: isR3ExtraConfirmed,
            r3ConfirmationReason: req.r3Count > 0 ? trimmedReason : nil,
            r3ConfirmedItemCount: req.r3Count > 0 ? req.r3Count : nil,
            confirmedBy: confirmedBy,
            confirmedAt: confirmedAt
        )
    }
}

/// 事务执行后的单条历史摘要（严格分离估算空间、实测卷容量变化与账本释放字节）。
public struct OperationExecutionSummary: Sendable, Identifiable, Equatable {
    public var id: UUID { manifest.id }
    public let manifest: OperationManifest
    public let status: OperationStatus
    public let actualFreedBytes: Int64?
    public var outcomes: [OperationItemOutcome]
    public let observedVolumeDeltaBytes: Int64?
    public let pendingReconciliationRecords: [ReconciliationRecord]
    public var undoErrorByItemID: [UUID: String]

    public init(
        operation: StoredOperation,
        observedVolumeDeltaBytes: Int64?,
        pendingReconciliationRecords: [ReconciliationRecord] = [],
        undoErrorByItemID: [UUID: String] = [:]
    ) {
        self.manifest = operation.manifest
        self.status = operation.status
        self.actualFreedBytes = operation.actualFreedBytes
        self.outcomes = operation.outcomes
        self.observedVolumeDeltaBytes = observedVolumeDeltaBytes
        self.pendingReconciliationRecords = pendingReconciliationRecords
        self.undoErrorByItemID = undoErrorByItemID
    }

    private init(
        manifest: OperationManifest,
        status: OperationStatus,
        actualFreedBytes: Int64?,
        outcomes: [OperationItemOutcome],
        observedVolumeDeltaBytes: Int64?,
        pendingReconciliationRecords: [ReconciliationRecord],
        undoErrorByItemID: [UUID: String]
    ) {
        self.manifest = manifest
        self.status = status
        self.actualFreedBytes = actualFreedBytes
        self.outcomes = outcomes
        self.observedVolumeDeltaBytes = observedVolumeDeltaBytes
        self.pendingReconciliationRecords = pendingReconciliationRecords
        self.undoErrorByItemID = undoErrorByItemID
    }

    /// 保留同一会话已观测的整卷容量差值与撤销冲突提示，其余状态以持久化账本与对账记录为准；
    /// 当整笔事务从 `.pending` 推进至终态时，清除此前针对 pending 拒绝产生的过期错误提示。
    public func mergingSessionMetadata(from existing: OperationExecutionSummary) -> OperationExecutionSummary {
        let mergedUndoErrors = (existing.status == .pending && status != .pending)
            ? [:]
            : existing.undoErrorByItemID
        return OperationExecutionSummary(
            manifest: manifest,
            status: status,
            actualFreedBytes: actualFreedBytes,
            outcomes: outcomes,
            observedVolumeDeltaBytes: existing.observedVolumeDeltaBytes ?? observedVolumeDeltaBytes,
            pendingReconciliationRecords: pendingReconciliationRecords,
            undoErrorByItemID: mergedUndoErrors
        )
    }

    /// 仅当整笔事务已进入受支持的终态（非 `.pending`）时，才允许按单项状态与对账记录进一步判定可撤销性。
    private var supportsUndoByOperationStatus: Bool {
        switch status {
        case .pending:
            return false
        case .completed, .partiallyCompleted, .cancelled, .failed:
            return true
        }
    }

    /// 清单估算可回收字节数（未知为 `nil`，与实测卷容量变化独立）。
    public var estimatedReclaimableBytes: Int64? {
        manifest.estimatedReclaimableBytes
    }

    /// 判断指定条目当前是否允许触发安全不覆盖撤销。
    public func canUndo(itemID: UUID) -> Bool {
        // 卸载保留历史，即使有废纸篓位置也不提供应用内撤销。
        guard manifest.operationType != .uninstall, supportsUndoByOperationStatus else { return false }
        guard pendingReconciliationRecords.isEmpty else { return false }
        guard let outcome = outcomes.first(where: { $0.itemID == itemID }) else {
            return false
        }
        return outcome.status == .completed && outcome.trashPath != nil
    }
}

/// 事务中心与 `#7` / `#21` 底层安全执行引擎之间的抽象服务协议。
public protocol CleanTransactionServicing: Sendable {
    func staticPreflight(manifest: OperationManifest) async throws -> StaticPreflightReport
    func issueAuthorization(manifest: OperationManifest, confirmation: RiskConfirmation) async throws -> DeletionAuthorization
    func revokeAuthorization(authorizationID: UUID, reason: String) async
    func execute(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        cancellationCheck: (@Sendable () -> Bool)?
    ) async throws -> DeletionExecutionResult
    func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome
    func loadRecentHistory(limit: Int) async throws -> [OperationExecutionSummary]
}

public extension CleanTransactionServicing {
    /// Fail-closed 默认实现：未实现历史账本读取的替身或服务显式报错，绝不静默返回空列表。
    func loadRecentHistory(limit: Int) async throws -> [OperationExecutionSummary] {
        _ = limit
        throw SpaceGuardError.storageError(reason: "当前事务服务未配置历史账本读取能力")
    }
}

/// 基于真实 `PreflightVerifier`、`AuthorizationAuthority`、`DeletionExecutorActor` 与 `UndoExecutorActor` 的安全事务服务。
public struct DeletionTransactionService: CleanTransactionServicing, Sendable {
    private let authority: AuthorizationAuthority
    private let preflightVerifier: PreflightVerifier
    private let executor: DeletionExecutorActor
    private let undoExecutor: UndoExecutorActor
    private let denylist: HardcodedDenylist
    private let clock: @Sendable () -> Date

    public init(
        authority: AuthorizationAuthority,
        preflightVerifier: PreflightVerifier = PreflightVerifier(),
        executor: DeletionExecutorActor,
        undoExecutor: UndoExecutorActor,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authority = authority
        self.preflightVerifier = preflightVerifier
        self.executor = executor
        self.undoExecutor = undoExecutor
        self.denylist = denylist
        self.clock = clock
    }

    public func staticPreflight(manifest: OperationManifest) async throws -> StaticPreflightReport {
        try preflightVerifier.staticPreflight(manifest: manifest, denylist: denylist)
    }

    public func issueAuthorization(manifest: OperationManifest, confirmation: RiskConfirmation) async throws -> DeletionAuthorization {
        try await authority.issue(
            manifest: manifest,
            confirmation: confirmation,
            now: clock(),
            denylist: denylist
        )
    }

    public func revokeAuthorization(authorizationID: UUID, reason: String) async {
        await authority.revoke(authorizationID: authorizationID, at: clock(), reason: reason)
    }

    public func execute(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        cancellationCheck: (@Sendable () -> Bool)?
    ) async throws -> DeletionExecutionResult {
        try await executor.execute(
            manifest: manifest,
            authorization: authorization,
            stepLimit: nil,
            cancellationCheck: cancellationCheck
        )
    }

    public func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
        try await undoExecutor.restore(operationID: operationID, itemID: itemID)
    }

    public func loadRecentHistory(limit: Int) async throws -> [OperationExecutionSummary] {
        let results = try await executor.recentOperationsWithReconciliation(limit: limit)
        return results.map { result in
            OperationExecutionSummary(
                operation: result.operation,
                observedVolumeDeltaBytes: result.observedVolumeDeltaBytes,
                pendingReconciliationRecords: result.pendingReconciliationRecords
            )
        }
    }
}
