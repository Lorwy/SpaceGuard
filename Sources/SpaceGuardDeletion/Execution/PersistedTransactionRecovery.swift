import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 条目已完成态的持久化细化说明。
public enum PersistedCompletedItemDetail: Sendable, Hashable {
    /// 已在账本中记录为移入废纸篓且携带非空去向路径。
    case movedToTrash(trashPath: String)
    /// 已在账本中记录为完成还原（保留历史废纸篓路径作审计证据）。
    case restored(previousTrashPath: String?)
}

/// 条目未完成态的持久化细化说明（无未决对账记录、无证据冲突）。
public enum PersistedIncompleteItemDetail: Sendable, Hashable {
    /// 账本状态仍为 `.pending`，尚未记录执行结果。
    case notStarted
    /// 已明确终止为跳过（未发生移动）。
    case skipped
    /// 执行前核验不一致，已中止该条目（未发生移动）。
    case toctouMismatch
    /// 已明确终止为失败（未发生移动）。
    case failed
}

/// 持久化证据与重提清单之间发现的冲突类型。
public enum PersistedEvidenceConflict: Sendable, Hashable {
    /// 对账日志中混入了其他 `operationID` 的记录。
    case crossOperationReconciliationRecord(recordOperationID: UUID, itemID: UUID)
    /// 重复提交清单的 `id` 与目标 `operationID` 不一致。
    case submittedManifestOperationIDMismatch(expected: UUID, actual: UUID)
    /// 重复提交清单为空。
    case emptySubmittedManifest
    /// 重复提交清单与已持久化清单不一致（含指纹、内容或原始 UTF-8 字节级路径差异）。
    case submittedManifestMismatch
    /// 账本记录的 `manifest.id` 与查询的 `operationID` 不一致。
    case storedOperationIDMismatch(expected: UUID, actual: UUID)
    /// 已持久化账本清单为空。
    case emptyStoredManifest
    /// 清单内存在重复条目 ID。
    case duplicateManifestItemID(itemID: UUID)
    /// 账本结果列表中存在重复条目 ID。
    case duplicateOutcomeItemID(itemID: UUID)
    /// 账本结果列表中存在不属于清单的条目 ID。
    case unmatchedOutcomeItemID(itemID: UUID)
    /// 清单条目缺失对应的账本结果记录。
    case missingOutcomeForManifestItem(itemID: UUID)
    /// 账本无该操作记录，但对账日志存在孤立记录。
    case orphanReconciliationWithoutLedger(itemID: UUID, state: ReconciliationState)
    /// 对账日志中存在不属于已持久化清单的孤立条目记录。
    case orphanReconciliationItemNotInManifest(itemID: UUID, state: ReconciliationState)
    /// 同一条目存在多条未决对账记录。
    case duplicateReconciliationRecords(itemID: UUID)
    /// 账本条目状态为 `.completed`，但缺少合法的绝对 `trashPath`。
    case completedOutcomeMissingTrashPath(itemID: UUID)
    /// 账本条目状态为 `.restored`，但缺少合法的绝对 `trashPath`。
    case restoredOutcomeInvalidTrashPath(itemID: UUID)
    /// 传入的账本与对账日志未证明来自同一已核验完整性快照（Fail-Closed 阻断）。
    case unprovenReconciliationSnapshot
    /// 非 `.completed`/`.restored` 状态的账本条目异常携带了 `trashPath`。
    case nonCompletedOutcomeHasTrashPath(itemID: UUID, status: OperationItemStatus)
    /// 终态操作中仍残留 `.pending` 状态条目。
    case pendingItemInTerminalOperation(itemID: UUID, operationStatus: OperationStatus)
    /// 操作头状态与逐项明细汇总状态自相矛盾。
    case operationStatusConflictsWithItems(operationStatus: OperationStatus)
}

/// 条目处于「未知」态的具体原因（必须暂停对账，严禁自动重试移动）。
public enum PersistedUnknownItemReason: Sendable, Hashable {
    /// 存在未决对账记录（如 `inFlight`、`movedPendingLedger`、`unresolvedExecution` 等）。
    case pendingReconciliation(state: ReconciliationState, trashPath: String?)
    /// 账本或清单中无对应条目，但对账日志留有孤立记录。
    case orphanReconciliationRecord(state: ReconciliationState, trashPath: String?)
    /// 持久化证据存在冲突或自相矛盾。
    case conflictingEvidence(PersistedEvidenceConflict)
}

/// 单条目的持久化恢复三态分类。
public enum PersistedItemRecoveryState: Sendable, Hashable {
    /// 已完成（已移入废纸篓或已还原）。
    case completed(PersistedCompletedItemDetail)
    /// 未完成（未开始或已终态未移动）。
    case incomplete(PersistedIncompleteItemDetail)
    /// 未知（必须暂停对账，绝不自动移动或撤销）。
    case unknown(PersistedUnknownItemReason)
}

/// 绑定条目 ID 的持久化恢复分类条目。
public struct PersistedItemRecoveryEntry: Sendable, Hashable {
    /// 条目唯一标识。
    public let itemID: UUID
    /// 基于持久化证据计算出的三态分类。
    public let state: PersistedItemRecoveryState

    /// 创建恢复分类条目。
    public init(itemID: UUID, state: PersistedItemRecoveryState) {
        self.itemID = itemID
        self.state = state
    }
}

/// 整笔操作的持久化恢复分类。
public enum PersistedOperationClassification: Sendable, Hashable {
    /// 账本与对账日志均无该操作记录。
    case notRecorded
    /// 全部条目已完成或已还原，且操作头一致、无任何未决/冲突。
    case completed
    /// 无任何未知项或冲突，但至少存在未开始或终态未移动条目（或操作头尚未收口）。
    case incomplete
    /// 存在任意未知项、未决对账记录、孤立记录或持久化证据冲突。
    case unknown
}

/// 持久化证据快照来源完整性等级。
///
/// 裸 `StoredOperation` 与 `[ReconciliationRecord]` 数组无法自证“已核验为空、未读取失败且来自同一快照”；
/// 默认必须为 `.unproven`，并触发 Fail-Closed 返回 `.unknown`。
public enum PersistedEvidenceSnapshotQuality: Sendable, Hashable {
    /// 未证明账本与对账日志来自同一完整、权威读取快照（默认，一律阻断为 `.unknown`）。
    case unproven
    /// 调用方已通过权威跨进程锁与一致性读取确认两边来自同一完整快照（仅用于纯报告分类与合成测试，仍不授权任何移动）。
    case verifiedConsistentSnapshot
}

/// 面对中断、重启或重复提交时的只读处置说明。
///
/// 本枚举仅作纯报告展示，**不提供**任何可重提、可首次登记或可移动的放行信号。
public enum DuplicateSubmissionDisposition: Sendable, Hashable {
    /// 已在完整一致快照下确认账本与对账日志均无该操作记录（仍不构成执行放行）。
    case notRecorded
    /// 全部条目已完成或已还原，重复提交应幂等返回且零移动。
    case idempotentAlreadyCompleted
    /// 操作已终态且无未决项（含至少一个未移动终止项），重复提交应幂等返回且零移动。
    case idempotentAlreadyTerminalIncomplete
    /// 操作头仍为 `.pending` 但全部明细均已终态（崩溃发生在收口写头前），重启后无需任何移动。
    case pendingFinalizationNoMoveNeeded
    /// 干净中断且无任何未知项；已完成项绝不重移，未开始项仅作报告列出，绝不自动或凭本报告移动。
    case incompleteRequiresExplicitResume(notStartedItemIDs: [UUID])
    /// 存在未知项、未决对账记录、孤立记录、快照未证明或证据冲突，必须暂停且零移动零撤销。
    case blockedUnknownRequiresReconciliation
}

/// 整笔操作的持久化证据三态恢复只读报告。
public struct PersistedOperationRecoveryReport: Sendable, Hashable {
    /// 目标操作唯一标识。
    public let operationID: UUID
    /// 整笔操作的三态（含未登记）分类。
    public let classification: PersistedOperationClassification
    /// 面对中断、重启或重复提交时的只读处置建议。
    public let disposition: DuplicateSubmissionDisposition
    /// 按清单顺序排列的条目分类列表（孤立对账记录条目显式附加，绝不静默丢弃）。
    public let items: [PersistedItemRecoveryEntry]
    /// 全部检测到的持久化证据冲突。
    public let conflicts: [PersistedEvidenceConflict]

    /// 创建恢复分类报告。
    public init(
        operationID: UUID,
        classification: PersistedOperationClassification,
        disposition: DuplicateSubmissionDisposition,
        items: [PersistedItemRecoveryEntry],
        conflicts: [PersistedEvidenceConflict]
    ) {
        self.operationID = operationID
        self.classification = classification
        self.disposition = disposition
        self.items = items
        self.conflicts = conflicts
    }

    /// 分类为 `.completed` 的条目 ID 列表。
    public var completedItemIDs: [UUID] {
        items.compactMap { entry in
            if case .completed = entry.state { return entry.itemID }
            return nil
        }
    }

    /// 分类为 `.incomplete` 的条目 ID 列表。
    public var incompleteItemIDs: [UUID] {
        items.compactMap { entry in
            if case .incomplete = entry.state { return entry.itemID }
            return nil
        }
    }

    /// 分类为 `.unknown` 的条目 ID 列表。
    public var unknownItemIDs: [UUID] {
        items.compactMap { entry in
            if case .unknown = entry.state { return entry.itemID }
            return nil
        }
    }

    /// 查询指定条目的三态分类。
    public func itemState(for itemID: UUID) -> PersistedItemRecoveryState? {
        items.first(where: { $0.itemID == itemID })?.state
    }

    /// 固化「绝不自动重复移动」契约：任何恢复报告均恒返回 `false`。
    public var allowsAutomaticRetryMove: Bool { false }

    /// 判断指定条目是否严禁依据本纯报告发起移动。
    ///
    /// 本契约收窄为纯只读报告，不提供任何可重提或可移动放行信号，因此对所有条目恒返回 `true`。
    public func forbidsMove(for itemID: UUID) -> Bool {
        true
    }
}

/// 纯只读的持久化证据三态恢复分类器。
///
/// 仅消费已持久化的 `StoredOperation`、`ReconciliationRecord` 与可选 `submittedManifest`，
/// 在中断、重启、重复提交场景下严格区分「已完成 / 未完成 / 未知 / 未登记」，
/// 绝不执行任何磁盘 I/O、绝不修改账本或对账日志、绝不授权自动重复移动。
public struct PersistedTransactionRecovery: Sendable {
    /// 根据持久化账本、对账日志记录与可选的重复提交清单生成纯只读三态恢复分类报告。
    ///
    /// - Parameter snapshotQuality: 证据快照一致性证明等级，默认 `.unproven`（Fail-Closed 返回 `.unknown`）。
    public static func classify(
        operationID: UUID,
        storedOperation: StoredOperation?,
        reconciliationRecords: [ReconciliationRecord],
        submittedManifest: OperationManifest? = nil,
        snapshotQuality: PersistedEvidenceSnapshotQuality = .unproven
    ) -> PersistedOperationRecoveryReport {
        var conflicts: [PersistedEvidenceConflict] = []

        if snapshotQuality == .unproven {
            conflicts.append(.unprovenReconciliationSnapshot)
        }

        // 1. 隔离并记录跨操作对账记录污染
        var sameOpRecords: [ReconciliationRecord] = []
        for record in reconciliationRecords {
            if record.operationID != operationID {
                conflicts.append(
                    .crossOperationReconciliationRecord(
                        recordOperationID: record.operationID,
                        itemID: record.itemID
                    )
                )
            } else {
                sameOpRecords.append(record)
            }
        }
        let recordsByItemID = Dictionary(grouping: sameOpRecords, by: \.itemID)

        // 2. 校验可选重复提交清单本身的结构完整性与一致性
        if let submittedManifest {
            if submittedManifest.id != operationID {
                conflicts.append(
                    .submittedManifestOperationIDMismatch(expected: operationID, actual: submittedManifest.id)
                )
            }
            if submittedManifest.items.isEmpty {
                conflicts.append(.emptySubmittedManifest)
            }
            var seenSubmittedIDs: Set<UUID> = []
            for item in submittedManifest.items where !seenSubmittedIDs.insert(item.id).inserted {
                conflicts.append(.duplicateManifestItemID(itemID: item.id))
            }
            if let storedOperation, !manifestsAreByteIdentical(stored: storedOperation.manifest, submitted: submittedManifest) {
                conflicts.append(.submittedManifestMismatch)
            }
        }

        // 3. 账本无记录分支
        guard let storedOperation else {
            var entries: [PersistedItemRecoveryEntry] = []
            for record in sameOpRecords {
                let conflict = PersistedEvidenceConflict.orphanReconciliationWithoutLedger(
                    itemID: record.itemID,
                    state: record.state
                )
                conflicts.append(conflict)
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: record.itemID,
                        state: .unknown(
                            .orphanReconciliationRecord(
                                state: record.state,
                                trashPath: record.trashPath
                            )
                        )
                    )
                )
            }

            if !conflicts.isEmpty {
                return PersistedOperationRecoveryReport(
                    operationID: operationID,
                    classification: .unknown,
                    disposition: .blockedUnknownRequiresReconciliation,
                    items: entries,
                    conflicts: conflicts
                )
            }

            return PersistedOperationRecoveryReport(
                operationID: operationID,
                classification: .notRecorded,
                disposition: .notRecorded,
                items: [],
                conflicts: []
            )
        }

        // 4. 账本存在记录：先核验清单头与条目/结果结构完整性
        if storedOperation.manifest.id != operationID {
            conflicts.append(
                .storedOperationIDMismatch(expected: operationID, actual: storedOperation.manifest.id)
            )
        }
        if storedOperation.manifest.items.isEmpty {
            conflicts.append(.emptyStoredManifest)
        }

        var manifestItemIDs: Set<UUID> = []
        for item in storedOperation.manifest.items where !manifestItemIDs.insert(item.id).inserted {
            conflicts.append(.duplicateManifestItemID(itemID: item.id))
        }

        var outcomesByItemID: [UUID: OperationItemOutcome] = [:]
        var duplicateOutcomeIDs: Set<UUID> = []
        for outcome in storedOperation.outcomes {
            if !manifestItemIDs.contains(outcome.itemID) {
                conflicts.append(.unmatchedOutcomeItemID(itemID: outcome.itemID))
                continue
            }
            if outcomesByItemID[outcome.itemID] != nil {
                duplicateOutcomeIDs.insert(outcome.itemID)
                conflicts.append(.duplicateOutcomeItemID(itemID: outcome.itemID))
            } else {
                outcomesByItemID[outcome.itemID] = outcome
            }
        }

        // 5. 逐条执行三态分类（未决对账记录优先级最高）
        var entries: [PersistedItemRecoveryEntry] = []
        var completedCount = 0
        var restoredCount = 0
        var pendingCount = 0
        var terminalIncompleteCount = 0
        var notStartedItemIDs: [UUID] = []

        for item in storedOperation.manifest.items {
            let itemID = item.id
            let itemRecords = recordsByItemID[itemID] ?? []

            if itemRecords.count > 1 {
                let conflict = PersistedEvidenceConflict.duplicateReconciliationRecords(itemID: itemID)
                conflicts.append(conflict)
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .unknown(.conflictingEvidence(conflict))
                    )
                )
                continue
            }

            if let record = itemRecords.first {
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .unknown(
                            .pendingReconciliation(
                                state: record.state,
                                trashPath: record.trashPath
                            )
                        )
                    )
                )
                continue
            }

            if duplicateOutcomeIDs.contains(itemID) {
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .unknown(.conflictingEvidence(.duplicateOutcomeItemID(itemID: itemID)))
                    )
                )
                continue
            }

            guard let outcome = outcomesByItemID[itemID] else {
                let conflict = PersistedEvidenceConflict.missingOutcomeForManifestItem(itemID: itemID)
                conflicts.append(conflict)
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .unknown(.conflictingEvidence(conflict))
                    )
                )
                continue
            }

            switch outcome.status {
            case .completed:
                guard let trashPath = validPersistedAbsoluteTrashPath(outcome.trashPath) else {
                    let conflict = PersistedEvidenceConflict.completedOutcomeMissingTrashPath(itemID: itemID)
                    conflicts.append(conflict)
                    entries.append(
                        PersistedItemRecoveryEntry(
                            itemID: itemID,
                            state: .unknown(.conflictingEvidence(conflict))
                        )
                    )
                    continue
                }
                completedCount += 1
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .completed(.movedToTrash(trashPath: trashPath))
                    )
                )

            case .restored:
                guard let trashPath = validPersistedAbsoluteTrashPath(outcome.trashPath) else {
                    let conflict = PersistedEvidenceConflict.restoredOutcomeInvalidTrashPath(itemID: itemID)
                    conflicts.append(conflict)
                    entries.append(
                        PersistedItemRecoveryEntry(
                            itemID: itemID,
                            state: .unknown(.conflictingEvidence(conflict))
                        )
                    )
                    continue
                }
                restoredCount += 1
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .completed(.restored(previousTrashPath: trashPath))
                    )
                )

            case .pending:
                if outcome.trashPath != nil {
                    let conflict = PersistedEvidenceConflict.nonCompletedOutcomeHasTrashPath(
                        itemID: itemID,
                        status: .pending
                    )
                    conflicts.append(conflict)
                    entries.append(
                        PersistedItemRecoveryEntry(
                            itemID: itemID,
                            state: .unknown(.conflictingEvidence(conflict))
                        )
                    )
                    continue
                }
                if storedOperation.status != .pending {
                    let conflict = PersistedEvidenceConflict.pendingItemInTerminalOperation(
                        itemID: itemID,
                        operationStatus: storedOperation.status
                    )
                    conflicts.append(conflict)
                    entries.append(
                        PersistedItemRecoveryEntry(
                            itemID: itemID,
                            state: .unknown(.conflictingEvidence(conflict))
                        )
                    )
                    continue
                }
                pendingCount += 1
                notStartedItemIDs.append(itemID)
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .incomplete(.notStarted)
                    )
                )

            case .skipped, .toctouMismatch, .failed:
                if outcome.trashPath != nil {
                    let conflict = PersistedEvidenceConflict.nonCompletedOutcomeHasTrashPath(
                        itemID: itemID,
                        status: outcome.status
                    )
                    conflicts.append(conflict)
                    entries.append(
                        PersistedItemRecoveryEntry(
                            itemID: itemID,
                            state: .unknown(.conflictingEvidence(conflict))
                        )
                    )
                    continue
                }
                terminalIncompleteCount += 1
                let detail: PersistedIncompleteItemDetail = switch outcome.status {
                case .skipped: .skipped
                case .toctouMismatch: .toctouMismatch
                default: .failed
                }
                entries.append(
                    PersistedItemRecoveryEntry(
                        itemID: itemID,
                        state: .incomplete(detail)
                    )
                )
            }
        }

        // 附加对账日志中未出现在清单里的孤立记录（绝不静默丢弃）
        for record in sameOpRecords where !manifestItemIDs.contains(record.itemID) {
            conflicts.append(
                .orphanReconciliationItemNotInManifest(
                    itemID: record.itemID,
                    state: record.state
                )
            )
            entries.append(
                PersistedItemRecoveryEntry(
                    itemID: record.itemID,
                    state: .unknown(
                        .orphanReconciliationRecord(
                            state: record.state,
                            trashPath: record.trashPath
                        )
                    )
                )
            )
        }

        let hasUnknownItem = entries.contains {
            if case .unknown = $0.state { return true }
            return false
        }

        // 6. 在无未知项与无冲突前提下校验操作头状态与明细汇总一致性
        let totalCompletedOrRestored = completedCount + restoredCount
        let totalItems = storedOperation.manifest.items.count
        if !hasUnknownItem && conflicts.isEmpty {
            let headConsistent: Bool = switch storedOperation.status {
            case .pending:
                true
            case .completed:
                pendingCount == 0 && totalCompletedOrRestored == totalItems
            case .partiallyCompleted:
                pendingCount == 0 && totalCompletedOrRestored > 0 && totalCompletedOrRestored < totalItems
            case .cancelled, .failed:
                pendingCount == 0 && totalCompletedOrRestored == 0 && terminalIncompleteCount == totalItems
            }
            if !headConsistent {
                conflicts.append(.operationStatusConflictsWithItems(operationStatus: storedOperation.status))
            }
        }

        if hasUnknownItem || !conflicts.isEmpty {
            return PersistedOperationRecoveryReport(
                operationID: operationID,
                classification: .unknown,
                disposition: .blockedUnknownRequiresReconciliation,
                items: entries,
                conflicts: conflicts
            )
        }

        // 全部条目已完成或已还原，且操作头为 .completed
        if storedOperation.status == .completed {
            return PersistedOperationRecoveryReport(
                operationID: operationID,
                classification: .completed,
                disposition: .idempotentAlreadyCompleted,
                items: entries,
                conflicts: []
            )
        }

        // 操作头仍为 .pending，区分干净中断与崩溃在收口写头前
        if storedOperation.status == .pending {
            let disposition: DuplicateSubmissionDisposition = pendingCount == 0
                ? .pendingFinalizationNoMoveNeeded
                : .incompleteRequiresExplicitResume(notStartedItemIDs: notStartedItemIDs)
            return PersistedOperationRecoveryReport(
                operationID: operationID,
                classification: .incomplete,
                disposition: disposition,
                items: entries,
                conflicts: []
            )
        }

        // 其余已终态未完全完成（partiallyCompleted / cancelled / failed）
        return PersistedOperationRecoveryReport(
            operationID: operationID,
            classification: .incomplete,
            disposition: .idempotentAlreadyTerminalIncomplete,
            items: entries,
            conflicts: []
        )
    }

    /// 校验提交清单与已持久化清单在指纹、内容及原始 UTF-8 字节级路径上完全一致。
    private static func manifestsAreByteIdentical(
        stored: OperationManifest,
        submitted: OperationManifest
    ) -> Bool {
        guard stored.fingerprint == submitted.fingerprint,
              stored == submitted,
              stored.items.count == submitted.items.count else {
            return false
        }
        for (storedItem, submittedItem) in zip(stored.items, submitted.items) {
            if !storedItem.canonicalPath.utf8.elementsEqual(submittedItem.canonicalPath.utf8) {
                return false
            }
        }
        return true
    }

    /// 校验已持久化的废纸篓路径符合 `FeatureSchema` 约束（非空、非纯空白、无 `\0` 且为以 `/` 开头的绝对路径）。
    private static func validPersistedAbsoluteTrashPath(_ rawPath: String?) -> String? {
        guard let rawPath,
              !rawPath.isEmpty,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawPath.contains("\0"),
              rawPath.utf8.first == 0x2F else {
            return nil
        }
        return rawPath
    }
}
