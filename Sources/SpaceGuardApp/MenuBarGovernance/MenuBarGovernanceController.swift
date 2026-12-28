import AppKit
import CoreGraphics
import Foundation
import Observation

/// 状态栏治理核心会话控制器：统一编排方案 A（零权限双分隔符 + 哨兵旁箭头）与方案 B（辅助功能一键归位）。
@MainActor
@Observable
final class MenuBarGovernanceController {
    private(set) var settings: MenuBarGovernanceSettings
    private(set) var visualState: MenuBarToggleVisualState = .collapsed
    private(set) var items: [MenuBarItemSlot] = []
    private(set) var lastScanDate: Date?
    private(set) var isReconciling: Bool = false
    private(set) var isSeparatorOrderValid: Bool = true
    var feedback: MenuBarGovernanceFeedback?

    let accessibilityChecker: AccessibilityPermissionChecker

    private let store: any MenuBarGovernancePreferencesStore
    private let statusDriver: any MenuBarStatusItemDriver
    private let scanner: MenuBarItemScanner
    private let arranger: MenuBarItemArranger
    private let localization: LocalizationController
    private let settleDelayNanoseconds: UInt64
    private let menuBarBoundsProvider: @MainActor () -> CGRect

    /// 从右键快捷菜单打开主窗口「状态栏治理」页的回调。
    var onRequestOpenGovernancePage: (@MainActor () -> Void)?

    private var autoHideTask: Task<Void, Never>?
    private var hasStarted = false

    init(
        store: any MenuBarGovernancePreferencesStore = UserDefaultsMenuBarGovernanceStore(),
        statusDriver: (any MenuBarStatusItemDriver)? = nil,
        scanner: MenuBarItemScanner = MenuBarItemScanner(),
        arranger: MenuBarItemArranger = MenuBarItemArranger(),
        accessibilityChecker: AccessibilityPermissionChecker = AccessibilityPermissionChecker(),
        localization: LocalizationController = LocalizationController(),
        settleDelayNanoseconds: UInt64 = 160_000_000,
        menuBarBoundsProvider: (@MainActor () -> CGRect)? = nil
    ) {
        self.store = store
        self.settings = store.load()
        self.statusDriver = statusDriver ?? (
            LocalStateStorageLayout.isRunningUnderUnitTests
                ? MockMenuBarStatusItemDriver()
                : LiveNSStatusBarDriver()
        )
        self.scanner = scanner
        self.arranger = arranger
        self.accessibilityChecker = accessibilityChecker
        self.localization = localization
        self.settleDelayNanoseconds = settleDelayNanoseconds
        self.menuBarBoundsProvider = menuBarBoundsProvider ?? { Self.defaultPrimaryMenuBarBounds() }
        self.statusDriver.delegate = self
    }

    // MARK: - 统计计算属性

    /// 第三方可治理项（排除系统固定项与 SpaceGuard 自身）。
    var governableItems: [MenuBarItemSlot] {
        items.filter(\.isGovernable)
    }

    /// 实际位于常显区的可治理图标数量。
    var visibleCount: Int {
        governableItems.filter { $0.currentSection == .visible }.count
    }

    /// 实际位于折叠收纳区的可治理图标数量。
    var hiddenCount: Int {
        governableItems.filter { $0.currentSection == .hidden }.count
    }

    /// 实际位于彻底隐藏区的可治理图标数量。
    var alwaysHiddenCount: Int {
        governableItems.filter { $0.currentSection == .alwaysHidden }.count
    }

    /// 已设定规则但当前位置偏离规则的图标数量。
    var pendingReconcileCount: Int {
        governableItems.filter(\.needsReconcile).count
    }

    /// 当前是否已安装状态栏控制项。
    var isStatusBarActive: Bool {
        statusDriver.isInstalled
    }

    // MARK: - 生命周期

    /// 应用启动后按持久化偏好装配状态栏箭头与分隔符。
    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        accessibilityChecker.refresh()
        if settings.isEnabled {
            statusDriver.install(
                alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
                visualState: visualState
            )
        }
        refreshItems()

        // 仅在非单元测试态且用户主动启用「自动归位」并已授权辅助功能时，延迟待系统状态栏稳定后自动归位
        if !LocalStateStorageLayout.isRunningUnderUnitTests,
           settings.isEnabled,
           settings.autoReconcileEnabled,
           accessibilityChecker.isGranted,
           pendingReconcileCount > 0 {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1_200))
                guard let self,
                      self.settings.isEnabled,
                      self.settings.autoReconcileEnabled,
                      self.accessibilityChecker.isGranted else {
                    return
                }
                await self.applyAllPendingRules()
            }
        }
    }

    /// 应用退出前立即移除所有治理分隔符，确保系统恢复全部状态栏图标显示。
    func prepareForTermination() {
        cancelAutoHideTimer()
        statusDriver.uninstall()
    }

    /// 本地化语言切换后刷新状态栏箭头 tooltip。
    func refreshLocalization() {
        guard statusDriver.isInstalled else { return }
        statusDriver.updateLayout(
            alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            visualState: visualState
        )
    }

    // MARK: - 方案 A：展开 / 收起 / 配置切换

    func setEnabled(_ enabled: Bool) {
        guard settings.isEnabled != enabled else { return }
        settings.isEnabled = enabled
        persistSettings()

        if enabled {
            visualState = .collapsed
            statusDriver.install(
                alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
                visualState: visualState
            )
            feedback = MenuBarGovernanceFeedback(
                tone: .success,
                message: localization.text("menubar_gov.feedback.enabled")
            )
        } else {
            cancelAutoHideTimer()
            visualState = .collapsed
            statusDriver.uninstall()
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text("menubar_gov.feedback.disabled")
            )
        }
        refreshItems()
    }

    func setAlwaysHiddenSectionEnabled(_ enabled: Bool) {
        guard settings.isAlwaysHiddenSectionEnabled != enabled else { return }
        settings.isAlwaysHiddenSectionEnabled = enabled
        if !enabled {
            // 关闭彻底隐藏区时，将原本指派为彻底隐藏的规则降级为折叠区，避免规则悬空
            for (key, value) in settings.rules where value == .alwaysHidden {
                settings.rules[key] = .hidden
            }
            if visualState == .allRevealed {
                visualState = .hiddenExpanded
            }
        }
        persistSettings()
        if settings.isEnabled {
            statusDriver.updateLayout(
                alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
                visualState: visualState
            )
        }
        refreshItems()
    }

    func setAutoHideEnabled(_ enabled: Bool) {
        settings.autoHideEnabled = enabled
        persistSettings()
        if !enabled {
            cancelAutoHideTimer()
        } else if visualState == .hiddenExpanded {
            scheduleAutoHideIfNeeded()
        }
    }

    func setAutoHideDelaySeconds(_ seconds: Int) {
        settings.autoHideDelaySeconds = MenuBarGovernanceSettings.clampedDelay(seconds)
        persistSettings()
        if visualState == .hiddenExpanded && settings.autoHideEnabled {
            scheduleAutoHideIfNeeded()
        }
    }

    func setAutoReconcileEnabled(_ enabled: Bool) {
        settings.autoReconcileEnabled = enabled
        persistSettings()
    }

    /// 切换常规折叠区展开/收起（若当前为全部显露态则先收起）。
    func toggleHiddenSection() {
        guard settings.isEnabled else { return }
        switch visualState {
        case .collapsed:
            setVisualState(.hiddenExpanded, allowAutoHide: true)
        case .hiddenExpanded, .allRevealed:
            setVisualState(.collapsed, allowAutoHide: false)
        }
    }

    /// 切换「临时全部显露（含彻底隐藏区）」，用于查看彻底隐藏图标或手动 `⌘ + 拖动` 整理。
    func toggleRevealAll() {
        guard settings.isEnabled else { return }
        if visualState == .allRevealed {
            setVisualState(.collapsed, allowAutoHide: false)
        } else {
            setVisualState(.allRevealed, allowAutoHide: false)
        }
    }

    /// 立即收起全部隐藏区域。
    func collapseAll() {
        guard settings.isEnabled else { return }
        setVisualState(.collapsed, allowAutoHide: false)
    }

    // MARK: - 盘点与方案 B 自动归位

    /// 扫描并更新当前菜单栏图标列表与实时分区状态。
    func refreshItems() {
        accessibilityChecker.refresh()
        let frames = statusDriver.currentSeparatorFrames()
        let bounds = menuBarBoundsProvider()
        isSeparatorOrderValid = frames.isSeparatorOrderValid
        items = scanner.scan(
            separatorFrames: frames,
            rules: settings.rules,
            isGovernanceEnabled: settings.isEnabled,
            isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            menuBarBounds: bounds
        )
        lastScanDate = Date()
    }

    /// 用户在治理页面为指定图标选择目标分区：
    /// - 立即持久化规则；
    /// - 若已开启治理并已授权辅助功能：自动通过方案 B 移入目标分区并复核；
    /// - 若未授权辅助功能：保持方案 A 零权限降级并给出清晰操作指引。
    @discardableResult
    func setTargetSection(_ section: MenuBarSection, for item: MenuBarItemSlot) async -> MenuBarMoveOutcome {
        guard item.isGovernable else { return .itemNotMovable }

        // 若用户选择了彻底隐藏但尚未启用彻底隐藏区，自动启用它
        if section == .alwaysHidden && !settings.isAlwaysHiddenSectionEnabled {
            settings.isAlwaysHiddenSectionEnabled = true
            if settings.isEnabled {
                statusDriver.updateLayout(
                    alwaysHiddenEnabled: true,
                    visualState: visualState
                )
            }
        }

        settings.rules[item.id] = section
        persistSettings()
        refreshItems()

        guard settings.isEnabled else {
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text("menubar_gov.feedback.rule_saved_disabled", item.displayName)
            )
            return .separatorUnavailable
        }

        if let latest = items.first(where: { $0.id == item.id }), latest.currentSection == section {
            feedback = MenuBarGovernanceFeedback(
                tone: .success,
                message: localization.text(
                    "menubar_gov.feedback.already_in_section",
                    item.displayName,
                    localization.text(section.titleKey)
                )
            )
            return .alreadyInTargetSection
        }

        accessibilityChecker.refresh()
        guard accessibilityChecker.isGranted else {
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text(
                    "menubar_gov.feedback.rule_saved_manual_hint",
                    item.displayName,
                    localization.text(section.titleKey)
                )
            )
            return .permissionRequired
        }

        return await performAutomaticMove(slotID: item.id, displayName: item.displayName, to: section)
    }

    /// 清除单个图标的自定义规则（保持当前位置不变）。
    func clearRule(for item: MenuBarItemSlot) {
        settings.rules.removeValue(forKey: item.id)
        persistSettings()
        refreshItems()
    }

    /// 对当前全部偏离已存规则的图标执行批量自动归位。
    func applyAllPendingRules() async {
        guard settings.isEnabled else {
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.enable_first")
            )
            return
        }

        accessibilityChecker.refresh()
        guard accessibilityChecker.isGranted else {
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.accessibility_required")
            )
            return
        }

        refreshItems()
        let pending = items.filter(\.needsReconcile)
        guard !pending.isEmpty else {
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text("menubar_gov.feedback.all_in_sync")
            )
            return
        }

        var movedCount = 0
        var failedCount = 0
        let previousState = visualState

        isReconciling = true
        cancelAutoHideTimer()
        defer {
            isReconciling = false
            setVisualState(previousState, allowAutoHide: previousState == .hiddenExpanded)
            refreshItems()
        }

        for targetItem in pending {
            guard let desired = targetItem.desiredSection else { continue }
            let outcome = await executeSingleMoveWithinSession(slotID: targetItem.id, to: desired)
            switch outcome {
            case .moved, .alreadyInTargetSection:
                movedCount += 1
            default:
                failedCount += 1
            }
        }

        if failedCount == 0 {
            feedback = MenuBarGovernanceFeedback(
                tone: .success,
                message: localization.text("menubar_gov.feedback.reconcile_success", "\(movedCount)")
            )
        } else {
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.reconcile_partial", "\(movedCount)", "\(failedCount)")
            )
        }
    }

    /// 清空全部治理规则并临时展开所有图标，方便用户从头整理。
    func resetAllRulesAndReveal() {
        settings.rules.removeAll()
        persistSettings()
        if settings.isEnabled {
            setVisualState(.allRevealed, allowAutoHide: false)
        }
        refreshItems()
        feedback = MenuBarGovernanceFeedback(
            tone: .info,
            message: localization.text("menubar_gov.feedback.rules_reset")
        )
    }

    // MARK: - 内部实现

    private func performAutomaticMove(
        slotID: String,
        displayName: String,
        to targetSection: MenuBarSection
    ) async -> MenuBarMoveOutcome {
        guard !isReconciling else { return .separatorUnavailable }
        let previousState = visualState
        isReconciling = true
        cancelAutoHideTimer()

        let outcome = await executeSingleMoveWithinSession(slotID: slotID, to: targetSection)

        isReconciling = false
        // 移动后若原为收起态且刚把图标隐藏，恢复收起态让用户直观看到“立刻隐藏”效果
        let restoredState: MenuBarToggleVisualState = (previousState == .allRevealed) ? .allRevealed : .collapsed
        setVisualState(restoredState, allowAutoHide: false)
        refreshItems()

        switch outcome {
        case .moved:
            feedback = MenuBarGovernanceFeedback(
                tone: .success,
                message: localization.text(
                    "menubar_gov.feedback.moved_success",
                    displayName,
                    localization.text(targetSection.titleKey)
                )
            )
        case .alreadyInTargetSection:
            feedback = MenuBarGovernanceFeedback(
                tone: .success,
                message: localization.text(
                    "menubar_gov.feedback.already_in_section",
                    displayName,
                    localization.text(targetSection.titleKey)
                )
            )
        case .verificationFailed:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_verify_failed", displayName)
            )
        case .targetOutOfVisibleBounds:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_out_of_bounds", displayName)
            )
        case .sourceWindowMismatch:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_source_mismatch", displayName)
            )
        default:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_failed", displayName)
            )
        }

        return outcome
    }

    private func executeSingleMoveWithinSession(
        slotID: String,
        to targetSection: MenuBarSection
    ) async -> MenuBarMoveOutcome {
        // 1. 按需展开目标涉及的区域：若源与目标都不涉及彻底隐藏区，仅展开折叠区以减少刘海屏溢出压力
        let currentSectionHint = items.first(where: { $0.id == slotID })?.currentSection
        let needsAlwaysHiddenRevealed = (targetSection == .alwaysHidden) || (currentSectionHint == .alwaysHidden)
        let revealMode: MenuBarToggleVisualState = needsAlwaysHiddenRevealed ? .allRevealed : .hiddenExpanded
        statusDriver.updateLayout(
            alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            visualState: revealMode
        )
        let bounds = menuBarBoundsProvider()
        guard let (framesBefore, targetSlot) = await waitForStableTargetSlot(
            slotID: slotID,
            targetSection: targetSection,
            menuBarBounds: bounds
        ) else {
            let framesCheck = statusDriver.currentSeparatorFrames()
            if framesCheck.hiddenSeparatorFrame == nil
                || (targetSection == .alwaysHidden && framesCheck.alwaysHiddenSeparatorFrame == nil) {
                return .separatorUnavailable
            }
            return .itemNotMovable
        }

        if targetSlot.currentSection == targetSection {
            return .alreadyInTargetSection
        }

        // 2. 执行平滑 ⌘ + 拖拽（内置拖动前实时顶层 windowID 归属复核，防止抓错相邻 App）
        let moveResult = await arranger.moveItem(
            windowID: targetSlot.windowID,
            itemFrame: targetSlot.frame,
            to: targetSection,
            separatorFrames: framesBefore,
            menuBarBounds: bounds,
            windowListProvider: scanner.provider
        )
        guard moveResult == .moved else {
            return moveResult
        }

        // 3. 等待 WindowServer 完成重排并复核最终落位
        await sleepForLayoutSettle()
        let framesAfter = statusDriver.currentSeparatorFrames()
        let snapshotAfter = scanner.scan(
            separatorFrames: framesAfter,
            rules: settings.rules,
            isGovernanceEnabled: settings.isEnabled,
            isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            menuBarBounds: bounds
        )
        guard let verifiedSlot = snapshotAfter.first(where: { $0.windowID == targetSlot.windowID })
            ?? snapshotAfter.first(where: { $0.id == slotID }) else {
            return .verificationFailed(actualSection: targetSlot.currentSection)
        }
        if verifiedSlot.currentSection == targetSection {
            return .moved
        }
        return .verificationFailed(actualSection: verifiedSlot.currentSection)
    }

    /// 展开后轮询等待目标图标与分隔符在主屏可视菜单栏中稳定落位（连续两次采样坐标一致即放行）。
    private func waitForStableTargetSlot(
        slotID: String,
        targetSection: MenuBarSection,
        menuBarBounds: CGRect
    ) async -> (MenuBarSeparatorFrames, MenuBarItemSlot)? {
        await sleepForLayoutSettle()

        var previousMidX: CGFloat?
        let maxAttempts = (settleDelayNanoseconds == 0) ? 1 : 4

        for attempt in 0..<maxAttempts {
            let frames = statusDriver.currentSeparatorFrames()
            let hasRequiredSeparators = frames.hiddenSeparatorFrame != nil
                && (targetSection != .alwaysHidden || frames.alwaysHiddenSeparatorFrame != nil)

            let snapshot = scanner.scan(
                separatorFrames: frames,
                rules: settings.rules,
                isGovernanceEnabled: settings.isEnabled,
                isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
                menuBarBounds: menuBarBounds
            )
            if hasRequiredSeparators, let slot = snapshot.first(where: { $0.id == slotID }) {
                let inVisibleX = slot.frame.midX >= menuBarBounds.minX + 1
                    && slot.frame.midX <= menuBarBounds.maxX - 1
                if maxAttempts == 1 {
                    return (frames, slot)
                }
                if inVisibleX, let previousMidX, abs(previousMidX - slot.frame.midX) <= 1.0 {
                    return (frames, slot)
                }
                previousMidX = slot.frame.midX
            }

            if attempt + 1 < maxAttempts {
                try? await Task.sleep(nanoseconds: max(settleDelayNanoseconds / 2, 70_000_000))
            }
        }

        // 最后兜底读取一次最新快照交由外层进一步做严格 windowID 复核
        let finalFrames = statusDriver.currentSeparatorFrames()
        let finalSnapshot = scanner.scan(
            separatorFrames: finalFrames,
            rules: settings.rules,
            isGovernanceEnabled: settings.isEnabled,
            isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            menuBarBounds: menuBarBounds
        )
        guard let slot = finalSnapshot.first(where: { $0.id == slotID }) else {
            return nil
        }
        return (finalFrames, slot)
    }

    private func setVisualState(_ newState: MenuBarToggleVisualState, allowAutoHide: Bool) {
        visualState = newState
        cancelAutoHideTimer()
        if settings.isEnabled {
            statusDriver.updateLayout(
                alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
                visualState: newState
            )
        }
        if allowAutoHide && newState == .hiddenExpanded && settings.autoHideEnabled {
            scheduleAutoHideIfNeeded()
        }
    }

    private func scheduleAutoHideIfNeeded() {
        cancelAutoHideTimer()
        guard settings.autoHideEnabled, visualState == .hiddenExpanded else { return }
        let delay = settings.autoHideDelaySeconds
        autoHideTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, self.settings.autoHideEnabled, self.visualState == .hiddenExpanded, !self.isReconciling else {
                return
            }
            self.setVisualState(.collapsed, allowAutoHide: false)
        }
    }

    private func cancelAutoHideTimer() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    private func persistSettings() {
        store.save(settings)
    }

    private func sleepForLayoutSettle() async {
        guard settleDelayNanoseconds > 0 else { return }
        try? await Task.sleep(nanoseconds: settleDelayNanoseconds)
    }

    private static func defaultPrimaryMenuBarBounds() -> CGRect {
        LiveMenuBarWindowListProvider.primaryScreenMenuBarBounds()
    }
}

// MARK: - MenuBarStatusItemsDelegate

extension MenuBarGovernanceController: MenuBarStatusItemsDelegate {
    func statusItemsDidClickToggle(optionPressed: Bool) {
        if optionPressed && settings.isAlwaysHiddenSectionEnabled {
            toggleRevealAll()
        } else {
            toggleHiddenSection()
        }
    }

    func statusItemsDidRequestRevealAllToggle() {
        toggleRevealAll()
    }

    func statusItemsDidRequestReconcileAll() {
        Task { @MainActor [weak self] in
            await self?.applyAllPendingRules()
        }
    }

    func statusItemsDidRequestOpenGovernanceWindow() {
        onRequestOpenGovernancePage?()
    }

    func statusItemsDidRequestDisableGovernance() {
        setEnabled(false)
    }

    func statusItemsContextMenuLocalization() -> LocalizationController {
        localization
    }

    func statusItemsCurrentVisualState() -> MenuBarToggleVisualState {
        visualState
    }

    func statusItemsIsAlwaysHiddenEnabled() -> Bool {
        settings.isAlwaysHiddenSectionEnabled
    }

    func statusItemsCanAutoReconcile() -> Bool {
        accessibilityChecker.isGranted && pendingReconcileCount > 0
    }
}
