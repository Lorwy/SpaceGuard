import Foundation
import Observation
import os
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage

/// 事务中心当前工作流阶段。
public enum OpsFlowPhase: Sendable, Equatable {
    /// 空闲等待载入不可变清单
    case idle
    /// 正在展示不可变清单静态预检结果与分层风险确认
    case previewing(OperationManifest, StaticPreflightReport)
    /// 正在执行废纸篓移入事务
    case executing(UUID)
    /// 事务已结束（包含成功、部分失败或执行中取消）
    case finished(OperationExecutionSummary)
    /// 用户在预览确认阶段主动取消（零授权、零执行）
    case cancelled(UUID)
}

/// 事务预览与撤销中心 ViewModel。
///
/// 完整管理从「不可变清单预览 → 显式分层风险确认 → 用户取消/安全执行 → 部分失败展示 → 冲突安全不覆盖撤销」的状态流转。
@MainActor
@Observable
public final class OpsCenterViewModel {
    /// 当前流程阶段
    public private(set) var phase: OpsFlowPhase = .idle

    /// 当前预览清单的分层风险确认草稿
    public var confirmationDraft: RiskConfirmationDraft = RiskConfirmationDraft()

    /// 已执行事务的历史记录列表（最新在前）
    public private(set) var history: [OperationExecutionSummary] = []

    /// 最近一次预检、授权、执行或撤销失败的可读错误提示
    public private(set) var errorMessage: String?

    private let service: any CleanTransactionServicing
    private let clock: @Sendable () -> Date
    private var activeAuthorizationID: UUID?
    private let activeCancellationFlag = OSAllocatedUnfairLock(initialState: false)

    public init(
        service: any CleanTransactionServicing,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.service = service
        self.clock = clock
    }

    /// 当前是否已满足确认并执行条件。
    public var canConfirmAndExecute: Bool {
        guard case let .previewing(manifest, _) = phase else {
            return false
        }
        return confirmationDraft.isSatisfied(for: manifest)
    }

    /// 载入不可变清单并运行 `#7` 只读静态预检，进入事务预览阶段。
    public func beginPreview(for manifest: OperationManifest) async {
        errorMessage = nil
        confirmationDraft = RiskConfirmationDraft()
        activeAuthorizationID = nil
        activeCancellationFlag.withLock { $0 = false }

        do {
            let report = try await service.staticPreflight(manifest: manifest)
            phase = .previewing(manifest, report)
        } catch {
            phase = .idle
            errorMessage = "静态预检未通过：\(error.localizedDescription)"
        }
    }

    /// 用户在预览阶段取消：绝不签发或立即撤销授权、绝不调用执行器。
    public func cancelPreview() async {
        guard case let .previewing(manifest, _) = phase else {
            return
        }
        if let authID = activeAuthorizationID {
            await service.revokeAuthorization(authorizationID: authID, reason: "用户在事务预览阶段取消")
            activeAuthorizationID = nil
        }
        confirmationDraft = RiskConfirmationDraft()
        errorMessage = nil
        phase = .cancelled(manifest.id)
    }

    /// 在确认全部风险门禁后签发授权并执行事务；若执行器返回部分失败或取消，如实记录摘要。
    @discardableResult
    public func confirmAndExecute() async -> OperationExecutionSummary? {
        guard case let .previewing(manifest, report) = phase else {
            return nil
        }
        guard confirmationDraft.isSatisfied(for: manifest) else {
            errorMessage = "请先完成当前清单所需的全部分层风险确认"
            return nil
        }

        errorMessage = nil
        activeCancellationFlag.withLock { $0 = false }
        let confirmation = confirmationDraft.makeConfirmation(
            for: manifest,
            confirmedBy: "user",
            confirmedAt: clock()
        )
        phase = .executing(manifest.id)

        do {
            let authorization = try await service.issueAuthorization(manifest: manifest, confirmation: confirmation)
            activeAuthorizationID = authorization.id

            let flag = activeCancellationFlag
            let result = try await service.execute(
                manifest: manifest,
                authorization: authorization,
                cancellationCheck: {
                    flag.withLock { $0 }
                }
            )
            activeAuthorizationID = nil

            let summary = OperationExecutionSummary(
                operation: result.operation,
                observedVolumeDeltaBytes: result.observedVolumeDeltaBytes,
                pendingReconciliationRecords: result.pendingReconciliationRecords
            )
            upsertHistory(summary)
            phase = .finished(summary)
            return summary
        } catch {
            if let authID = activeAuthorizationID {
                await service.revokeAuthorization(authorizationID: authID, reason: "事务执行异常或中止")
                activeAuthorizationID = nil
            }
            confirmationDraft = RiskConfirmationDraft()
            phase = .previewing(manifest, report)
            errorMessage = "事务执行失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 请求中止正在执行中的事务：同步置位取消标志并撤销活跃授权。
    public func cancelActiveExecution() async {
        activeCancellationFlag.withLock { $0 = true }
        if let authID = activeAuthorizationID {
            await service.revokeAuthorization(authorizationID: authID, reason: "用户在执行过程中主动取消")
            activeAuthorizationID = nil
        }
    }

    /// 对指定事务的单个已移入废纸篓条目发起安全不覆盖撤销。
    ///
    /// 若目的地存在冲突文件或底层拒绝还原，必须保留原条目 `.completed` 状态并展示中文冲突说明，绝不覆盖。
    @discardableResult
    public func undoItem(operationID: UUID, itemID: UUID) async -> Bool {
        errorMessage = nil
        do {
            let updatedOutcome = try await service.restore(operationID: operationID, itemID: itemID)
            applyUpdatedOutcome(updatedOutcome, forOperationID: operationID)
            return true
        } catch {
            let reason = "撤销已拒绝（未覆盖任何文件）：\(error.localizedDescription)"
            setUndoError(reason, forOperationID: operationID, itemID: itemID)
            errorMessage = reason
            return false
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
