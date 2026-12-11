import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardRules

/// 候选清理视图的 ViewModel，负责类别筛选、安全勾选控制、OTA 版本回滚及不可变清单构建。
///
/// 严禁直接访问文件系统或执行删除；所有候选的勾选与清单生成均严格受限于
/// `CleanCandidateItem.isSelectable` 与 `ManifestBuilder` 静态门禁。
@MainActor
@Observable
public final class CleanViewModel {
    /// 全部清理候选项
    public private(set) var items: [CleanCandidateItem]

    /// 当前选中的规则类别筛选条件；`nil` 表示显示全部类别
    public var selectedCategory: CleanCandidateCategory?

    /// `#22` 开发工程 / Git Worktree 候选区块状态（缺失时显示未启用，不阻塞通用清理）
    public var devSectionState: DevCleanupSectionState

    /// 当前 OTA 规则包状态快照
    public private(set) var otaStatus: OTAStatusSnapshot

    /// 最近一次 OTA 回滚或清单构建的错误信息
    public private(set) var lastErrorMessage: String?

    /// 是否正在执行 OTA 状态刷新、检查更新、恢复或回滚
    public private(set) var isPerformingOTAOperation: Bool = false

    /// 宿主显式注入的可信防版本倒退水位线（绝不自动伪造 `Date()`）
    public var trustedRecoveryWatermark: Date? {
        didSet {
            if oldValue != trustedRecoveryWatermark {
                pendingRecoveryConfirmation = nil
                isConfirmingOTARecovery = false
            }
        }
    }

    /// 是否处于锁定档案恢复至基线的二次确认态
    public private(set) var isConfirmingOTARecovery: Bool = false

    private var pendingRecoveryConfirmation: (status: OTAStatusSnapshot, watermark: Date)?
    private let otaController: (any OTARulePackControlling)?

    public init(
        items: [CleanCandidateItem] = [],
        selectedCategory: CleanCandidateCategory? = nil,
        devSectionState: DevCleanupSectionState = .unavailable(reason: "开发工程与 Worktree 发现模块未启用"),
        otaStatus: OTAStatusSnapshot = OTAStatusSnapshot(),
        otaController: (any OTARulePackControlling)? = nil,
        trustedRecoveryWatermark: Date? = nil
    ) {
        self.items = items
        self.selectedCategory = selectedCategory
        self.devSectionState = devSectionState
        self.otaStatus = otaStatus
        self.otaController = otaController
        self.trustedRecoveryWatermark = trustedRecoveryWatermark
    }

    /// 当前是否允许触发手动 OTA 更新检查。
    public var canCheckForOTAUpdates: Bool {
        otaController != nil
            && otaStatus.supportsManualSync
            && !isPerformingOTAOperation
            && !otaStatus.isPausedForRecovery
    }

    /// 当前是否满足恢复锁定 OTA 档案的前置门禁（必须具备可信水位线）。
    public var canRecoverLockedOTAArchive: Bool {
        otaController != nil
            && otaStatus.isPausedForRecovery
            && trustedRecoveryWatermark != nil
            && !isPerformingOTAOperation
    }

    /// 按当前类别筛选后的候选项列表。
    public var filteredItems: [CleanCandidateItem] {
        guard let selectedCategory else { return items }
        return items.filter { $0.category == selectedCategory }
    }

    /// 当前已合法选中的候选项列表。
    public var selectedItems: [CleanCandidateItem] {
        items.filter { $0.isSelectable && $0.isSelected }
    }

    /// 已选条目数量。
    public var selectedCount: Int {
        selectedItems.count
    }

    /// 已选条目可信预计可释放空间（任一项未知时整体为 `nil`，绝不以逻辑大小替代）。
    public var selectedEstimatedReclaimableBytes: Int64? {
        let selected = selectedItems
        guard !selected.isEmpty else { return 0 }
        var total: Int64 = 0
        for item in selected {
            guard let est = item.estimatedReclaimableBytes else {
                return nil
            }
            total += est
        }
        return total
    }

    /// 当前是否存在可提交到事务预览的合法选中项。
    public var canPrepareTransaction: Bool {
        !selectedItems.isEmpty
    }

    /// 设置指定候选项的勾选状态；对于禁选条目一律拒绝并保持 `false`。
    @discardableResult
    public func setSelection(_ selected: Bool, for itemID: UUID) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else {
            return false
        }
        guard items[idx].isSelectable else {
            items[idx].isSelected = false
            return false
        }
        items[idx].isSelected = selected
        lastErrorMessage = nil
        return true
    }

    /// 应用安全默认勾选：仅选中合法、非不确定且允许默认选中的 R1 条目。
    public func applyDefaultSelections() {
        for idx in items.indices {
            let item = items[idx]
            let shouldSelect = item.isSelectable
                && !item.isUncertaintyFlagged
                && item.effectiveRisk.allowsDefaultSelection
                && item.classification.defaultSelected
            items[idx].isSelected = shouldSelect
        }
    }

    /// 清空全部勾选状态。
    public func clearAllSelections() {
        for idx in items.indices {
            items[idx].isSelected = false
        }
    }

    /// 通过 `ManifestBuilder` 构建不可变删除事务清单。
    public func buildManifest(
        operationType: OperationType = .cleanup,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        manifestID: UUID = UUID(),
        createdAt: Date = Date()
    ) throws -> OperationManifest {
        do {
            let candidates = selectedItems.map { $0.makeDeletionCandidate() }
            let manifest = try ManifestBuilder.build(
                from: candidates,
                operationType: operationType,
                denylist: denylist,
                manifestID: manifestID,
                createdAt: createdAt
            )
            lastErrorMessage = nil
            return manifest
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    /// 刷新 OTA 规则包当前版本、同步状态与回滚历史。
    public func refreshOTAStatus() async {
        guard let otaController, !isPerformingOTAOperation else { return }
        isPerformingOTAOperation = true
        defer { isPerformingOTAOperation = false }
        let updated = await otaController.loadStatus()
        otaStatus = updated
        invalidateRecoveryConfirmationIfStatusChanged(updated)
    }

    /// 显式手动触发一次 OTA 在线更新检查。
    public func checkForOTAUpdatesManually() async {
        await performOTATransition(actionLabel: "OTA 检查更新") { controller in
            try await controller.checkForUpdatesManually()
        }
    }

    /// 显式开启或关闭 OTA 周期性自动检查。
    public func setOTAAutomaticCheckEnabled(_ enabled: Bool) async {
        await performOTATransition(actionLabel: "OTA 自动检查设置") { controller in
            try await controller.setAutomaticCheckEnabled(enabled)
        }
    }

    /// 进入锁定档案恢复的二次确认态（绑定当前锁定状态与宿主可信水位线）。
    public func requestLockedOTARecoveryConfirmation() {
        guard otaController != nil else {
            clearRecoveryConfirmation()
            lastErrorMessage = "当前未配置 OTA 规则控制器"
            return
        }
        guard otaStatus.isPausedForRecovery else {
            clearRecoveryConfirmation()
            lastErrorMessage = "当前 OTA 档案未处于锁定状态"
            return
        }
        guard let watermark = trustedRecoveryWatermark else {
            clearRecoveryConfirmation()
            lastErrorMessage = "缺少可信防倒退水位线，禁止重置损坏档案"
            return
        }
        guard !isPerformingOTAOperation else {
            lastErrorMessage = "OTA 操作正在进行中，请等待当前操作完成"
            return
        }
        lastErrorMessage = nil
        pendingRecoveryConfirmation = (status: otaStatus, watermark: watermark)
        isConfirmingOTARecovery = true
    }

    /// 取消锁定档案恢复的二次确认态。
    public func cancelLockedOTARecoveryConfirmation() {
        clearRecoveryConfirmation()
    }

    /// 校验并一次性消费已绑定的二次确认与宿主可信水位线，执行备份损坏档案并恢复至内置基线。
    /// 绝不接受调用方传入未证明来源的日期参数；未确认、已取消或状态/水位线变更一律拒绝且不调用控制器。
    public func recoverLockedOTAArchiveToBaseline() async {
        guard !isPerformingOTAOperation else {
            lastErrorMessage = "OTA 操作正在进行中，请等待当前操作完成"
            return
        }
        let consumedConfirmation = pendingRecoveryConfirmation
        clearRecoveryConfirmation()

        guard otaController != nil else {
            lastErrorMessage = "当前未配置 OTA 规则控制器"
            return
        }
        guard let consumedConfirmation else {
            lastErrorMessage = "请先完成锁定档案恢复的二次确认"
            return
        }
        guard otaStatus.isPausedForRecovery, consumedConfirmation.status == otaStatus else {
            lastErrorMessage = "OTA 锁定状态已发生变化，请重新确认恢复操作"
            return
        }
        guard let hostWatermark = trustedRecoveryWatermark else {
            lastErrorMessage = "缺少可信防倒退水位线，禁止重置损坏档案"
            return
        }
        guard consumedConfirmation.watermark == hostWatermark else {
            lastErrorMessage = "可信防倒退水位线已变更，请重新确认恢复操作"
            return
        }

        await performOTATransition(actionLabel: "OTA 档案恢复") { controller in
            try await controller.recoverLockedArchiveToBaseline(
                trustedMinimumPublishedAt: hostWatermark,
                expectedLockReason: consumedConfirmation.status.lockReason
            )
        }
    }

    /// 执行 OTA 一键回滚至上一有效版本（或基线）。
    public func rollbackOTAToPrevious() async {
        await performOTATransition(actionLabel: "OTA 回滚") { controller in
            try await controller.rollbackToPrevious()
        }
    }

    /// 执行 OTA 回滚至指定历史版本。
    public func rollbackOTA(to version: String) async {
        await performOTATransition(actionLabel: "OTA 回滚") { controller in
            try await controller.rollback(to: version)
        }
    }

    private func clearRecoveryConfirmation() {
        pendingRecoveryConfirmation = nil
        isConfirmingOTARecovery = false
    }

    private func invalidateRecoveryConfirmationIfStatusChanged(_ updatedStatus: OTAStatusSnapshot) {
        if let pending = pendingRecoveryConfirmation, pending.status != updatedStatus {
            clearRecoveryConfirmation()
        }
    }

    private func performOTATransition(
        actionLabel: String,
        _ operation: (any OTARulePackControlling) async throws -> OTAStatusSnapshot
    ) async {
        guard let otaController else {
            lastErrorMessage = "当前未配置 OTA 规则控制器"
            return
        }
        guard !isPerformingOTAOperation else {
            lastErrorMessage = "OTA 操作正在进行中，请等待当前操作完成"
            return
        }
        isPerformingOTAOperation = true
        defer { isPerformingOTAOperation = false }
        do {
            let updated = try await operation(otaController)
            otaStatus = updated
            invalidateRecoveryConfirmationIfStatusChanged(updated)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "\(actionLabel)失败：\(error.localizedDescription)"
            let refreshed = await otaController.loadStatus()
            otaStatus = refreshed
            invalidateRecoveryConfirmationIfStatusChanged(refreshed)
        }
    }
}
