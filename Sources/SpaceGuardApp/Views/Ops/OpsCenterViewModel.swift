import Foundation
import Observation
import os
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage

/// 持久化历史与对账日志核验状态。
public enum OpsHistoryVerificationState: Sendable, Equatable {
    /// 尚未加载或核验持久化历史与对账日志
    case unverified
    /// 已通过账本与对账日志核验（可为空历史）
    case verified
    /// 账本或对账日志核验失败，已锁定撤销操作
    case failed(String)
}

/// 事务中心当前工作流阶段。
public enum OpsFlowPhase: Sendable, Equatable {
    /// 空闲等待载入不可变清单
    case idle
    /// 正在对指定清单与独立请求身份执行只读静态预检
    case preparingPreview(manifestID: UUID, requestID: UUID)
    /// 正在展示不可变清单静态预检结果与分层风险确认
    case previewing(OperationManifest, StaticPreflightReport)
    /// 正在执行废纸篓移入事务（强绑定单次执行身份）
    case executing(manifestID: UUID, executionID: UUID)
    /// 事务已结束（包含成功、部分失败或执行中取消）
    case finished(OperationExecutionSummary)
    /// 用户在预览或执行阶段主动取消
    case cancelled(UUID)
}

/// 事务预览与撤销中心 ViewModel。
///
/// 完整管理从「不可变清单预览 → 显式分层风险确认 → 用户取消/安全执行 → 部分失败展示 → 冲突安全不覆盖撤销」的状态流转，
/// 并为每次预检请求与每次执行分配独立身份与取消/授权上下文，防止乱序异步完成互相覆盖。
@MainActor
@Observable
public final class OpsCenterViewModel {
    /// 单次执行独立的取消与授权归属上下文（不跨事务共享）。
    private final class ActiveExecutionContext: @unchecked Sendable {
        let executionID: UUID
        let manifestID: UUID
        private let cancellationFlag = OSAllocatedUnfairLock(initialState: false)
        private let authLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)

        init(manifestID: UUID, executionID: UUID = UUID()) {
            self.executionID = executionID
            self.manifestID = manifestID
        }

        var isCancelled: Bool {
            cancellationFlag.withLock { $0 }
        }

        func markCancelled() {
            cancellationFlag.withLock { $0 = true }
        }

        func bindAuthorization(_ id: UUID) {
            authLock.withLock { $0 = id }
        }

        func takeAuthorizationID() -> UUID? {
            authLock.withLock { current in
                let value = current
                current = nil
                return value
            }
        }
    }

    /// 当前流程阶段
    public private(set) var phase: OpsFlowPhase = .idle

    /// 当前预览清单的分层风险确认草稿
    public var confirmationDraft: RiskConfirmationDraft = RiskConfirmationDraft()

    /// 已执行事务的历史记录列表（最新在前）
    public private(set) var history: [OperationExecutionSummary] = []

    /// 最近一次预检、授权、执行或撤销失败的可读错误提示
    public private(set) var errorMessage: String?

    /// 是否正在加载持久化操作历史
    public private(set) var isLoadingHistory: Bool = false

    /// 持久化历史与对账日志核验状态（区分未核验、已核验与核验失败）
    public private(set) var historyVerificationState: OpsHistoryVerificationState = .unverified

    /// 最近一次持久化历史或对账日志加载失败的可读错误提示（非空时锁定撤销）
    public var historyLoadError: String? {
        if case let .failed(reason) = historyVerificationState {
            return reason
        }
        return nil
    }

    /// 是否因账本或对账日志核验失败而锁定全部撤销操作（fail-closed）
    public var isHistoryBlockedByError: Bool {
        if case .failed = historyVerificationState {
            return true
        }
        return false
    }

    /// 当前是否有事务正在执行
    public var isExecuting: Bool {
        activeExecution != nil
    }

    /// 历史列表为空时的状态提示（严格区分未读取、核验中、核验失败与已核验为空）。
    public var historyEmptyStateDescription: String {
        if isLoadingHistory {
            return "正在核验持久化历史与对账日志..."
        }
        switch historyVerificationState {
        case .unverified:
            return "尚未读取持久化历史记录，请点击「刷新历史记录」加载并核验"
        case .verified:
            return "已核验：暂无已执行事务记录"
        case .failed:
            return "持久化历史或对账日志核验失败，暂无法确认历史记录（已锁定撤销）"
        }
    }

    private enum ErrorMessageSource: Equatable {
        case historyVerificationFailure(UUID)
        case operation
    }

    private struct UndoRejection {
        let reason: String
        let bindToItem: Bool
        let errorSource: ErrorMessageSource
    }

    private struct ActiveUndoTarget: Equatable {
        let operationID: UUID
        let itemID: UUID
    }

    private let service: any CleanTransactionServicing
    private let clock: @Sendable () -> Date
    private var activePreviewRequestID: UUID?
    private var activeExecution: ActiveExecutionContext?
    private var cancellingExecutionID: UUID?
    private var activeUndoTarget: ActiveUndoTarget?
    private var verifiedOperationIDs: Set<UUID> = []
    @ObservationIgnored private var historyLoadEpoch: UInt64 = 0
    @ObservationIgnored private var activeHistoryLoadID: UUID?
    @ObservationIgnored private var currentHistoryFailureID: UUID?
    @ObservationIgnored private var errorMessageSource: ErrorMessageSource?

    /// 当前是否有安全撤销正在执行中（防止并发撤销以及与执行/历史刷新竞态）。
    var isUndoing: Bool {
        activeUndoTarget != nil
    }

    /// 当前活跃执行是否已收到中止请求（用于禁用重复点击与驱动“正在中止”状态提示）。
    var isCancellingExecution: Bool {
        guard let activeExecution else { return false }
        return cancellingExecutionID == activeExecution.executionID
    }

    public init(
        service: any CleanTransactionServicing,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.service = service
        self.clock = clock
    }

    /// 当前是否已满足确认并执行条件。
    public var canConfirmAndExecute: Bool {
        guard activeExecution == nil, activeUndoTarget == nil, case let .previewing(manifest, _) = phase else {
            return false
        }
        return confirmationDraft.isSatisfied(for: manifest)
    }

    /// 从持久化账本与对账日志加载最近事务历史（跨重启只读恢复；日志损坏或读取失败时锁定撤销）。
    public func loadPersistedHistory(limit: Int = 50) async {
        guard activeExecution == nil, activeUndoTarget == nil, !isLoadingHistory else {
            return
        }
        historyLoadEpoch &+= 1
        let capturedEpoch = historyLoadEpoch
        let loadID = UUID()
        activeHistoryLoadID = loadID
        isLoadingHistory = true
        defer {
            if activeHistoryLoadID == loadID {
                activeHistoryLoadID = nil
                isLoadingHistory = false
            }
        }

        do {
            let loaded = try await service.loadRecentHistory(limit: limit)
            guard activeHistoryLoadID == loadID,
                  capturedEpoch == historyLoadEpoch,
                  activeExecution == nil,
                  activeUndoTarget == nil else {
                return
            }
            let existingByID = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
            let merged = loaded.map { persisted -> OperationExecutionSummary in
                guard let existing = existingByID[persisted.id] else {
                    return persisted
                }
                return persisted.mergingSessionMetadata(from: existing)
            }
            history = merged
            verifiedOperationIDs = Set(merged.map(\.id))
            historyVerificationState = .verified
            if let failureID = currentHistoryFailureID {
                clearErrorMessage(onlyIf: .historyVerificationFailure(failureID))
                currentHistoryFailureID = nil
            }

            if case let .finished(activeSummary) = phase,
               let refreshed = merged.first(where: { $0.id == activeSummary.id }) {
                phase = .finished(refreshed)
            }
        } catch {
            guard activeHistoryLoadID == loadID,
                  capturedEpoch == historyLoadEpoch else {
                return
            }
            let reason = "加载持久化历史或对账日志失败，已锁定撤销：\(error.localizedDescription)"
            let failureID = UUID()
            verifiedOperationIDs.removeAll()
            currentHistoryFailureID = failureID
            historyVerificationState = .failed(reason)
            setErrorMessage(reason, source: .historyVerificationFailure(failureID))
        }
    }

    private func invalidateInFlightHistoryLoad() {
        historyLoadEpoch &+= 1
        activeHistoryLoadID = nil
        isLoadingHistory = false
    }

    private func setErrorMessage(_ message: String, source: ErrorMessageSource) {
        errorMessage = message
        errorMessageSource = source
    }

    private func clearErrorMessage(onlyIf expectedSource: ErrorMessageSource? = nil) {
        if let expectedSource, errorMessageSource != expectedSource {
            return
        }
        errorMessage = nil
        errorMessageSource = nil
    }

    /// 载入不可变清单并运行 `#7` 只读静态预检，进入事务预览阶段。
    ///
    /// 若当前已有事务正在执行，则拒绝启动新预检（不覆盖执行阶段、授权或取消状态）；
    /// 每次预检分配独立 `requestID`，过时请求返回时一律丢弃。
    @discardableResult
    public func beginPreview(for manifest: OperationManifest) async -> Bool {
        guard activeExecution == nil, activeUndoTarget == nil else {
            let message = activeUndoTarget != nil
                ? "当前已有撤销操作正在进行中，暂不能切换或启动新的清单预检"
                : "当前已有事务正在执行，暂不能切换或启动新的清单预检"
            setErrorMessage(message, source: .operation)
            return false
        }

        let requestID = UUID()
        activePreviewRequestID = requestID
        clearErrorMessage()
        confirmationDraft = RiskConfirmationDraft()
        phase = .preparingPreview(manifestID: manifest.id, requestID: requestID)

        do {
            let report = try await service.staticPreflight(manifest: manifest)
            guard activeExecution == nil,
                  activePreviewRequestID == requestID,
                  phase == .preparingPreview(manifestID: manifest.id, requestID: requestID) else {
                return false
            }
            activePreviewRequestID = nil
            phase = .previewing(manifest, report)
            return true
        } catch {
            guard activeExecution == nil,
                  activePreviewRequestID == requestID,
                  phase == .preparingPreview(manifestID: manifest.id, requestID: requestID) else {
                return false
            }
            activePreviewRequestID = nil
            phase = .idle
            setErrorMessage("静态预检未通过：\(error.localizedDescription)", source: .operation)
            return false
        }
    }

    /// 用户在预检中或预览确认阶段取消：作废当前预检请求并清零草稿，绝不触碰活跃执行。
    public func cancelPreview() async {
        switch phase {
        case let .preparingPreview(manifestID, _):
            activePreviewRequestID = nil
            confirmationDraft = RiskConfirmationDraft()
            clearErrorMessage()
            phase = .cancelled(manifestID)
        case let .previewing(manifest, _):
            activePreviewRequestID = nil
            confirmationDraft = RiskConfirmationDraft()
            clearErrorMessage()
            phase = .cancelled(manifest.id)
        default:
            return
        }
    }

    /// 在确认全部风险门禁后绑定独立执行上下文、签发授权并执行事务。
    @discardableResult
    public func confirmAndExecute() async -> OperationExecutionSummary? {
        guard activeExecution == nil else {
            return nil
        }
        guard activeUndoTarget == nil else {
            setErrorMessage("当前已有撤销操作正在进行中，暂不能执行新事务", source: .operation)
            return nil
        }
        guard case let .previewing(manifest, report) = phase else {
            return nil
        }
        guard confirmationDraft.isSatisfied(for: manifest) else {
            setErrorMessage("请先完成当前清单所需的全部分层风险确认", source: .operation)
            return nil
        }

        invalidateInFlightHistoryLoad()
        activePreviewRequestID = nil
        clearErrorMessage()
        let confirmation = confirmationDraft.makeConfirmation(
            for: manifest,
            confirmedBy: "user",
            confirmedAt: clock()
        )
        let context = ActiveExecutionContext(manifestID: manifest.id)
        activeExecution = context
        cancellingExecutionID = nil
        phase = .executing(manifestID: manifest.id, executionID: context.executionID)

        do {
            let authorization = try await service.issueAuthorization(manifest: manifest, confirmation: confirmation)
            context.bindAuthorization(authorization.id)

            if context.isCancelled {
                if let authID = context.takeAuthorizationID() {
                    await service.revokeAuthorization(authorizationID: authID, reason: "用户在授权签发期间主动取消")
                }
                finishExecutionContext(context)
                confirmationDraft = RiskConfirmationDraft()
                phase = .cancelled(manifest.id)
                return nil
            }

            let result = try await service.execute(
                manifest: manifest,
                authorization: authorization,
                cancellationCheck: {
                    context.isCancelled
                }
            )
            _ = context.takeAuthorizationID()
            finishExecutionContext(context)

            let summary = OperationExecutionSummary(
                operation: result.operation,
                observedVolumeDeltaBytes: result.observedVolumeDeltaBytes,
                pendingReconciliationRecords: result.pendingReconciliationRecords
            )
            invalidateInFlightHistoryLoad()
            upsertHistory(summary)
            if !isHistoryBlockedByError {
                verifiedOperationIDs.insert(summary.id)
            }
            phase = .finished(summary)
            return summary
        } catch {
            if let authID = context.takeAuthorizationID() {
                await service.revokeAuthorization(authorizationID: authID, reason: "事务执行异常或中止")
            }
            let wasCancelled = context.isCancelled
            finishExecutionContext(context)
            confirmationDraft = RiskConfirmationDraft()
            if wasCancelled {
                phase = .cancelled(manifest.id)
            } else {
                phase = .previewing(manifest, report)
                setErrorMessage("事务执行失败：\(error.localizedDescription)", source: .operation)
            }
            return nil
        }
    }

    /// 请求中止正在执行中的事务：严格按当前活跃执行上下文（及可选 `executionID`）置位取消标志并撤销其自身授权。
    public func cancelActiveExecution(executionID: UUID? = nil) async {
        guard let context = activeExecution else { return }
        if let executionID, executionID != context.executionID {
            return
        }
        cancellingExecutionID = context.executionID
        context.markCancelled()
        if let authID = context.takeAuthorizationID() {
            await service.revokeAuthorization(authorizationID: authID, reason: "用户在执行过程中主动取消")
        }
    }

    /// 当前是否允许对指定事务与条目发起安全撤销（与按钮禁用态和执行入口共用同一许可条件）。
    public func canUndoItem(operationID: UUID, itemID: UUID) -> Bool {
        undoRejection(operationID: operationID, itemID: itemID) == nil
    }

    private func undoRejection(operationID: UUID, itemID: UUID) -> UndoRejection? {
        guard activeExecution == nil else {
            return UndoRejection(
                reason: "当前已有事务正在执行，暂不能发起撤销",
                bindToItem: false,
                errorSource: .operation
            )
        }
        guard activeUndoTarget == nil else {
            return UndoRejection(
                reason: "当前已有撤销操作正在进行中，请等待当前撤销完成",
                bindToItem: false,
                errorSource: .operation
            )
        }
        guard !isLoadingHistory else {
            return UndoRejection(
                reason: "正在核验持久化历史与对账日志，核验完成前暂不能发起撤销",
                bindToItem: false,
                errorSource: .operation
            )
        }
        if case let .failed(reason) = historyVerificationState {
            return UndoRejection(
                reason: reason,
                bindToItem: false,
                errorSource: currentHistoryFailureID.map(ErrorMessageSource.historyVerificationFailure) ?? .operation
            )
        }
        guard let summary = history.first(where: { $0.id == operationID }),
              verifiedOperationIDs.contains(operationID) else {
            return UndoRejection(
                reason: "撤销已拒绝：目标事务尚未经过持久化历史核验或不存在",
                bindToItem: false,
                errorSource: .operation
            )
        }
        guard summary.pendingReconciliationRecords.isEmpty else {
            return UndoRejection(
                reason: "撤销已拒绝：存在 \(summary.pendingReconciliationRecords.count) 条未决对账记录",
                bindToItem: true,
                errorSource: .operation
            )
        }
        guard summary.status != .pending else {
            return UndoRejection(
                reason: "撤销已拒绝：目标事务仍处于处理中（pending），进入终态后方可撤销",
                bindToItem: true,
                errorSource: .operation
            )
        }
        guard summary.canUndo(itemID: itemID) else {
            return UndoRejection(
                reason: "撤销已拒绝：当前条目不满足安全撤销条件",
                bindToItem: true,
                errorSource: .operation
            )
        }
        return nil
    }

    /// 对指定事务的单个已移入废纸篓条目发起安全不覆盖撤销。
    ///
    /// 若目的地存在冲突文件或底层拒绝还原，必须保留原条目 `.completed` 状态并展示中文冲突说明，绝不覆盖。
    @discardableResult
    public func undoItem(operationID: UUID, itemID: UUID) async -> Bool {
        if let rejection = undoRejection(operationID: operationID, itemID: itemID) {
            if rejection.bindToItem {
                setUndoError(rejection.reason, forOperationID: operationID, itemID: itemID)
            }
            setErrorMessage(rejection.reason, source: rejection.errorSource)
            return false
        }
        invalidateInFlightHistoryLoad()
        let undoTarget = ActiveUndoTarget(operationID: operationID, itemID: itemID)
        activeUndoTarget = undoTarget
        clearErrorMessage()
        defer {
            if activeUndoTarget == undoTarget {
                activeUndoTarget = nil
            }
        }
        do {
            let updatedOutcome = try await service.restore(operationID: operationID, itemID: itemID)
            invalidateInFlightHistoryLoad()
            clearErrorMessage(onlyIf: .operation)
            applyUpdatedOutcome(updatedOutcome, forOperationID: operationID)
            return true
        } catch {
            invalidateInFlightHistoryLoad()
            if Self.isDefinitelyPreRestoreRejection(error) {
                let reason = "撤销已拒绝（未覆盖任何文件）：\(error.localizedDescription)"
                setUndoError(reason, forOperationID: operationID, itemID: itemID)
                setErrorMessage(reason, source: .operation)
            } else {
                // 非白名单错误（含对账结算失败如 systemCallFailed/permissionDenied/storageError 或未知错误）无法确认底层结果，
                // 必须失效全部本地核验并锁定所有后续撤销，直至重新加载核验账本与对账日志。
                let reason = "撤销结果待确认（账本或对账状态可能已变更，已暂停全部撤销直至重新核验）：\(error.localizedDescription)"
                let failureID = UUID()
                verifiedOperationIDs.removeAll()
                currentHistoryFailureID = failureID
                historyVerificationState = .failed(reason)
                setUndoError(reason, forOperationID: operationID, itemID: itemID)
                setErrorMessage(reason, source: .historyVerificationFailure(failureID))
            }
            return false
        }
    }

    /// 仅对明确发生在底层还原动作之前的安全拦截错误继续信任旧核验；
    /// 任何可能发生在还原后或账本/对账阶段的错误一律视为结果待确认。
    private static func isDefinitelyPreRestoreRejection(_ error: Error) -> Bool {
        guard let spaceGuardError = error as? SpaceGuardError else {
            return false
        }
        switch spaceGuardError {
        case .restoreConflict, .denylistBlocked, .riskLevelBlocked, .toctouMismatch, .invalidPath:
            return true
        case .permissionDenied, .systemCallFailed, .storageError, .signatureVerificationFailed, .invalidRulePack, .aiProtocolError, .cancelled:
            return false
        }
    }

    private func finishExecutionContext(_ context: ActiveExecutionContext) {
        if cancellingExecutionID == context.executionID {
            cancellingExecutionID = nil
        }
        if activeExecution?.executionID == context.executionID {
            activeExecution = nil
        }
    }

    private func upsertHistory(_ summary: OperationExecutionSummary) {
        if let idx = history.firstIndex(where: { $0.id == summary.id }) {
            history[idx] = summary
        } else {
            history.insert(summary, at: 0)
        }
    }

    private func applyUpdatedOutcome(_ outcome: OperationItemOutcome, forOperationID operationID: UUID) {
        guard let idx = history.firstIndex(where: { $0.id == operationID }) else { return }
        var current = history[idx]
        if let itemIdx = current.outcomes.firstIndex(where: { $0.itemID == outcome.itemID }) {
            current.outcomes[itemIdx] = outcome
        } else {
            current.outcomes.append(outcome)
        }
        current.undoErrorByItemID.removeValue(forKey: outcome.itemID)
        history[idx] = current

        if case let .finished(activeSummary) = phase, activeSummary.id == operationID {
            phase = .finished(current)
        }
    }

    private func setUndoError(_ message: String, forOperationID operationID: UUID, itemID: UUID) {
        guard let idx = history.firstIndex(where: { $0.id == operationID }) else { return }
        var current = history[idx]
        current.undoErrorByItemID[itemID] = message
        history[idx] = current

        if case let .finished(activeSummary) = phase, activeSummary.id == operationID {
            phase = .finished(current)
        }
    }
}
