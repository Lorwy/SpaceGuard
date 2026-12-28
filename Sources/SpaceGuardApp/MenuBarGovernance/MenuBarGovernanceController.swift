import AppKit
import CoreGraphics
import Foundation
import Observation

/// 状态栏治理核心会话控制器：
/// - 方案 A：零权限双分隔符 + 挨着哨兵的展开箭头（默认关闭，绝不擅自隐藏未设规则图标）；
/// - 方案 B：串行、可取消的状态机自动移动（接入 `NSScreen.auxiliaryTopRightArea` 刘海安全区守卫与防抢鼠标）；
/// - 系统同步：监听应用启停、屏幕变化、睡眠唤醒及展开/收起后自动刷新页面真实状态。
@MainActor
@Observable
final class MenuBarGovernanceController {
    private(set) var settings: MenuBarGovernanceSettings
    private(set) var visualState: MenuBarToggleVisualState = .allRevealed
    private(set) var items: [MenuBarItemSlot] = []
    private(set) var lastScanDate: Date?
    private(set) var operationPhase: MenuBarOperationPhase = .idle
    private(set) var isSeparatorOrderValid: Bool = true
    private(set) var currentSafeLayout: MenuBarSafeLayout = .defaultFallback
    var feedback: MenuBarGovernanceFeedback?

    let accessibilityChecker: AccessibilityPermissionChecker

    private let store: any MenuBarGovernancePreferencesStore
    private let statusDriver: any MenuBarStatusItemDriver
    private let scanner: MenuBarItemScanner
    private let arranger: MenuBarItemArranger
    private let localization: LocalizationController
    private let settleDelayNanoseconds: UInt64
    private let safeLayoutProvider: @MainActor () -> MenuBarSafeLayout
    private let observeSystemNotifications: Bool

    /// 从右键快捷菜单打开主窗口「状态栏治理」页的回调。
    var onRequestOpenGovernancePage: (@MainActor () -> Void)?

    private var autoHideTask: Task<Void, Never>?
    private var delayedRefreshTask: Task<Void, Never>?
    private var activeOperationTask: Task<Void, Never>?
    private var hasStarted = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var notificationCenterObservers: [NSObjectProtocol] = []

    init(
        store: any MenuBarGovernancePreferencesStore = UserDefaultsMenuBarGovernanceStore(),
        statusDriver: (any MenuBarStatusItemDriver)? = nil,
        scanner: MenuBarItemScanner = MenuBarItemScanner(),
        arranger: MenuBarItemArranger = MenuBarItemArranger(),
        accessibilityChecker: AccessibilityPermissionChecker = AccessibilityPermissionChecker(),
        localization: LocalizationController = LocalizationController(),
        settleDelayNanoseconds: UInt64 = 180_000_000,
        safeLayoutProvider: (@MainActor () -> MenuBarSafeLayout)? = nil,
        observeSystemNotifications: Bool? = nil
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
        self.safeLayoutProvider = safeLayoutProvider ?? { MenuBarSafeLayout.currentPrimary() }
        self.observeSystemNotifications = observeSystemNotifications ?? !LocalStateStorageLayout.isRunningUnderUnitTests
        self.statusDriver.delegate = self
    }

    // MARK: - 统计计算属性

    /// 是否正在执行串行移动或批量整理事务。
    var isReconciling: Bool {
        operationPhase.isBusy
    }

    /// 第三方可治理项（排除系统固定项与 SpaceGuard 自身）。
    var governableItems: [MenuBarItemSlot] {
        items.filter(\.isGovernable)
    }

    /// 实际位于常显区的可治理图标数量（治理关闭时仅统计可观测的常显数）。
    var visibleCount: Int {
        governableItems.filter { $0.actualSection == .visible }.count
    }

    /// 实际位于折叠收纳区的可治理图标数量。
    var hiddenCount: Int {
        governableItems.filter { $0.actualSection == .hidden }.count
    }

    /// 实际位于彻底隐藏区的可治理图标数量。
    var alwaysHiddenCount: Int {
        governableItems.filter { $0.actualSection == .alwaysHidden }.count
    }

    /// 已设定规则但实际分区尚未一致的图标数量。
    var pendingReconcileCount: Int {
        governableItems.filter(\.needsReconcile).count
    }

    /// 当前是否已安装状态栏控制项。
    var isStatusBarActive: Bool {
        statusDriver.isInstalled
    }

    // MARK: - 生命周期与系统事件监听

    /// 应用启动后按持久化偏好装配状态栏箭头与分隔符，并挂载系统事件监听。
    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        accessibilityChecker.refresh()

        if settings.isEnabled {
            // 仅当用户曾明确开启治理且已有保存规则时才默认收起；无规则时保持展开不擅自推走图标
            visualState = settings.rules.isEmpty ? .allRevealed : .collapsed
            statusDriver.install(
                alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
                visualState: visualState
            )
        }

        if observeSystemNotifications {
            registerSystemObservers()
        }

        refreshItems()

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
                      self.accessibilityChecker.isGranted,
                      !self.isReconciling else {
                    return
                }
                await self.applyAllPendingRules()
            }
        }
    }

    /// 应用退出前立即取消全部事务、卸载监听并移除所有治理分隔符，确保恢复全部状态栏图标显示。
    func prepareForTermination() {
        cancelActiveOperation(reasonFeedback: nil)
        cancelAutoHideTimer()
        delayedRefreshTask?.cancel()
        delayedRefreshTask = nil
        unregisterSystemObservers()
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

    /// 外部主动中止当前正在执行的自动移动事务（切屏、关闭治理、手动展开/收起等均先调用）。
    func cancelActiveOperation(reasonFeedback: MenuBarGovernanceFeedback? = nil) {
        activeOperationTask?.cancel()
        activeOperationTask = nil
        operationPhase = .idle
        if let reasonFeedback {
            feedback = reasonFeedback
        }
    }

    // MARK: - 方案 A：展开 / 收起 / 配置切换

    func setEnabled(_ enabled: Bool) {
        guard settings.isEnabled != enabled else { return }
        cancelActiveOperation()
        settings.isEnabled = enabled
        persistSettings()

        if enabled {
            // 首次开启治理时默认以展开态呈现分隔线，绝不擅自立即推走未设置规则的常用图标
            visualState = .allRevealed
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
            visualState = .allRevealed
            statusDriver.uninstall()
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text("menubar_gov.feedback.disabled")
            )
        }
        refreshItems()
        scheduleDelayedRefresh(milliseconds: 220)
    }

    func setAlwaysHiddenSectionEnabled(_ enabled: Bool) {
        guard settings.isAlwaysHiddenSectionEnabled != enabled else { return }
        cancelActiveOperation()
        settings.isAlwaysHiddenSectionEnabled = enabled
        if !enabled {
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
        scheduleDelayedRefresh(milliseconds: 200)
    }

    func setAutoHideEnabled(_ enabled: Bool) {
        settings.autoHideEnabled = enabled
        persistSettings()
        if !enabled {
            cancelAutoHideTimer()
        } else if visualState == .hiddenExpanded && !isReconciling {
            scheduleAutoHideIfNeeded()
        }
    }

    func setAutoHideDelaySeconds(_ seconds: Int) {
        settings.autoHideDelaySeconds = MenuBarGovernanceSettings.clampedDelay(seconds)
        persistSettings()
        if visualState == .hiddenExpanded && settings.autoHideEnabled && !isReconciling {
            scheduleAutoHideIfNeeded()
        }
    }

    func setAutoReconcileEnabled(_ enabled: Bool) {
        settings.autoReconcileEnabled = enabled
        persistSettings()
    }

    /// 切换常规折叠区展开/收起（若当前有自动移动任务先安全中止）。
    func toggleHiddenSection() {
        guard settings.isEnabled else { return }
        cancelActiveOperation()
        switch visualState {
        case .collapsed:
            setVisualState(.hiddenExpanded, allowAutoHide: true)
        case .hiddenExpanded, .allRevealed:
            setVisualState(.collapsed, allowAutoHide: false)
        }
        scheduleDelayedRefresh(milliseconds: 180)
    }

    /// 切换「临时全部显露（含彻底隐藏区）」。
    func toggleRevealAll() {
        guard settings.isEnabled else { return }
        cancelActiveOperation()
        if visualState == .allRevealed {
            setVisualState(.collapsed, allowAutoHide: false)
        } else {
            setVisualState(.allRevealed, allowAutoHide: false)
        }
        scheduleDelayedRefresh(milliseconds: 180)
    }

    /// 立即收起全部隐藏区域。
    func collapseAll() {
        guard settings.isEnabled else { return }
        cancelActiveOperation()
        setVisualState(.collapsed, allowAutoHide: false)
        scheduleDelayedRefresh(milliseconds: 180)
    }

    // MARK: - 盘点与方案 B 串行可取消自动移动

    /// 扫描并更新当前主屏安全区、菜单栏图标列表与真实拆分状态。
    func refreshItems() {
        accessibilityChecker.refresh()
        let safeLayout = safeLayoutProvider()
        currentSafeLayout = safeLayout
        let frames = statusDriver.currentSeparatorFrames()
        isSeparatorOrderValid = frames.isSeparatorOrderValid
        items = scanner.scan(
            separatorFrames: frames,
            rules: settings.rules,
            isGovernanceEnabled: settings.isEnabled,
            isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            safeLayout: safeLayout
        )
        lastScanDate = Date()
    }

    /// 用户在治理页面为指定图标选择目标分区（应用级稳定规则，进入单一串行可取消事务门禁）。
    @discardableResult
    func setTargetSection(_ section: MenuBarSection, for item: MenuBarItemSlot) async -> MenuBarMoveOutcome {
        guard item.isGovernable else { return .itemNotMovable }
        guard !isReconciling else {
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text("menubar_gov.feedback.busy")
            )
            return .cancelledByUser
        }

        if section == .alwaysHidden && !settings.isAlwaysHiddenSectionEnabled {
            settings.isAlwaysHiddenSectionEnabled = true
            if settings.isEnabled {
                statusDriver.updateLayout(
                    alwaysHiddenEnabled: true,
                    visualState: visualState
                )
            }
        }

        settings.rules[item.ruleKey] = section
        persistSettings()
        refreshItems()

        guard settings.isEnabled else {
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text("menubar_gov.feedback.rule_saved_disabled", item.displayName)
            )
            return .separatorUnavailable
        }

        // 查找同一应用规则键对应的所有当前未达目标的实时窗口（单图标 1 项，多图标整组处理）
        let targetSlots = items.filter { $0.ruleKey == item.ruleKey && $0.isGovernable }
        let slotsToMove = targetSlots.filter { $0.actualSection != section }
        if !targetSlots.isEmpty && slotsToMove.isEmpty {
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

        let targetWindowIDs = slotsToMove.isEmpty ? [item.windowID] : slotsToMove.map(\.windowID)
        return await runSerializedMoveTransaction(
            windowIDs: targetWindowIDs,
            ruleKey: item.ruleKey,
            displayName: item.displayName,
            to: section
        )
    }

    /// 清除单个应用的自定义规则（保持当前位置不变）。
    func clearRule(for item: MenuBarItemSlot) {
        settings.rules.removeValue(forKey: item.ruleKey)
        persistSettings()
        refreshItems()
    }

    /// 对当前全部未生效的规则执行单一串行、可取消的批量自动整理。
    func applyAllPendingRules() async {
        guard !isReconciling else { return }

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

        let previousState = visualState
        cancelAutoHideTimer()
        operationPhase = .batchReconciling(completed: 0, total: pending.count)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var movedCount = 0
            var failedCount = 0
            var interrupted = false

            for (index, targetItem) in pending.enumerated() {
                if Task.isCancelled {
                    interrupted = true
                    break
                }
                guard let desired = targetItem.desiredSection else { continue }
                self.operationPhase = .batchReconciling(completed: index, total: pending.count)

                let outcome = await self.executeSingleWindowMove(
                    windowID: targetItem.windowID,
                    ruleKey: targetItem.ruleKey,
                    to: desired
                )
                switch outcome {
                case .moved, .alreadyInTargetSection:
                    movedCount += 1
                case .cancelledByUser:
                    interrupted = true
                default:
                    failedCount += 1
                }
                if interrupted { break }
            }

            self.operationPhase = .idle
            self.activeOperationTask = nil

            if self.settings.isEnabled {
                let restoreState: MenuBarToggleVisualState = (previousState == .allRevealed && movedCount == 0)
                    ? .allRevealed
                    : .collapsed
                self.setVisualState(restoreState, allowAutoHide: false)
            }
            self.refreshItems()

            if interrupted {
                self.feedback = MenuBarGovernanceFeedback(
                    tone: .info,
                    message: self.localization.text("menubar_gov.feedback.move_cancelled")
                )
            } else if failedCount == 0 {
                self.feedback = MenuBarGovernanceFeedback(
                    tone: .success,
                    message: self.localization.text("menubar_gov.feedback.reconcile_success", "\(movedCount)")
                )
            } else {
                self.feedback = MenuBarGovernanceFeedback(
                    tone: .warning,
                    message: self.localization.text("menubar_gov.feedback.reconcile_partial", "\(movedCount)", "\(failedCount)")
                )
            }
        }

        activeOperationTask = task
        await task.value
    }

    /// 清空全部治理规则并临时展开所有图标，方便用户从头整理。
    func resetAllRulesAndReveal() {
        cancelActiveOperation()
        settings.rules.removeAll()
        persistSettings()
        if settings.isEnabled {
            setVisualState(.allRevealed, allowAutoHide: false)
        }
        refreshItems()
        scheduleDelayedRefresh(milliseconds: 180)
        feedback = MenuBarGovernanceFeedback(
            tone: .info,
            message: localization.text("menubar_gov.feedback.rules_reset")
        )
    }

    // MARK: - 串行可取消事务内部实现

    private func runSerializedMoveTransaction(
        windowIDs: [CGWindowID],
        ruleKey: String,
        displayName: String,
        to targetSection: MenuBarSection
    ) async -> MenuBarMoveOutcome {
        let previousState = visualState
        cancelAutoHideTimer()
        operationPhase = .moving(displayName: displayName)

        var finalOutcome: MenuBarMoveOutcome = .moved

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var overallOutcome: MenuBarMoveOutcome = .alreadyInTargetSection

            for windowID in windowIDs {
                if Task.isCancelled {
                    overallOutcome = .cancelledByUser
                    break
                }
                let singleOutcome = await self.executeSingleWindowMove(
                    windowID: windowID,
                    ruleKey: ruleKey,
                    to: targetSection
                )
                switch singleOutcome {
                case .moved:
                    if overallOutcome == .alreadyInTargetSection {
                        overallOutcome = .moved
                    }
                case .alreadyInTargetSection:
                    break
                default:
                    overallOutcome = singleOutcome
                    break
                }
                if overallOutcome != .moved && overallOutcome != .alreadyInTargetSection {
                    break
                }
            }

            finalOutcome = overallOutcome
            self.operationPhase = .idle
            self.activeOperationTask = nil

            if self.settings.isEnabled {
                let restoredState: MenuBarToggleVisualState
                if overallOutcome == .cancelledByUser {
                    restoredState = previousState
                } else if previousState == .allRevealed && overallOutcome != .moved {
                    restoredState = .allRevealed
                } else {
                    restoredState = .collapsed
                }
                self.setVisualState(restoredState, allowAutoHide: false)
            }
            self.refreshItems()
            self.publishMoveFeedback(outcome: overallOutcome, displayName: displayName, targetSection: targetSection)
        }

        activeOperationTask = task
        await task.value
        return finalOutcome
    }

    private func publishMoveFeedback(
        outcome: MenuBarMoveOutcome,
        displayName: String,
        targetSection: MenuBarSection
    ) {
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
        case .insufficientSafeSpace:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_insufficient_space", displayName)
            )
        case .sourceWindowMismatch:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_source_mismatch", displayName)
            )
        case .cancelledByUser:
            feedback = MenuBarGovernanceFeedback(
                tone: .info,
                message: localization.text("menubar_gov.feedback.move_cancelled")
            )
        case .verificationFailed:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_verify_failed", displayName)
            )
        default:
            feedback = MenuBarGovernanceFeedback(
                tone: .warning,
                message: localization.text("menubar_gov.feedback.move_failed", displayName)
            )
        }
    }

    private func executeSingleWindowMove(
        windowID: CGWindowID,
        ruleKey: String,
        to targetSection: MenuBarSection
    ) async -> MenuBarMoveOutcome {
        guard !Task.isCancelled else { return .cancelledByUser }

        let currentSlotHint = items.first(where: { $0.windowID == windowID })
        let needsAlwaysHiddenRevealed = (targetSection == .alwaysHidden) || (currentSlotHint?.actualSection == .alwaysHidden)
        let revealMode: MenuBarToggleVisualState = needsAlwaysHiddenRevealed ? .allRevealed : .hiddenExpanded

        statusDriver.updateLayout(
            alwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            visualState: revealMode
        )

        let safeLayout = safeLayoutProvider()
        currentSafeLayout = safeLayout

        guard let (framesBefore, targetSlot) = await waitForStableTargetWindow(
            windowID: windowID,
            ruleKey: ruleKey,
            targetSection: targetSection,
            safeLayout: safeLayout
        ) else {
            if Task.isCancelled { return .cancelledByUser }
            let framesCheck = statusDriver.currentSeparatorFrames()
            if !framesCheck.isSeparatorOrderValid
                || framesCheck.hiddenSeparatorFrame == nil
                || (targetSection == .alwaysHidden && framesCheck.alwaysHiddenSeparatorFrame == nil) {
                return .separatorUnavailable
            }
            return .itemNotMovable
        }

        if targetSlot.actualSection == targetSection {
            return .alreadyInTargetSection
        }

        // 执行受刘海安全区 + 顶层 windowID 双重校验的可取消拖拽
        let moveResult = await arranger.moveItem(
            windowID: targetSlot.windowID,
            itemFrame: targetSlot.frame,
            to: targetSection,
            separatorFrames: framesBefore,
            safeLayout: safeLayout,
            windowListProvider: scanner.provider
        )
        guard moveResult == .moved else {
            return moveResult
        }

        // 等待 WindowServer 布局稳定后按同一 windowID 复核最终实际分区
        do {
            try await sleepForLayoutSettle()
            try Task.checkCancellation()
        } catch {
            return .cancelledByUser
        }

        let framesAfter = statusDriver.currentSeparatorFrames()
        let snapshotAfter = scanner.scan(
            separatorFrames: framesAfter,
            rules: settings.rules,
            isGovernanceEnabled: settings.isEnabled,
            isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            safeLayout: safeLayout
        )
        guard let verifiedSlot = snapshotAfter.first(where: { $0.windowID == targetSlot.windowID }) else {
            return .verificationFailed(actualSection: nil)
        }
        if verifiedSlot.actualSection == targetSection {
            return .moved
        }
        return .verificationFailed(actualSection: verifiedSlot.actualSection)
    }

    /// 展开后轮询等待目标窗口在主屏刘海右侧安全区稳定落位（连续两次坐标变化 <= 1pt 即放行）。
    private func waitForStableTargetWindow(
        windowID: CGWindowID,
        ruleKey: String,
        targetSection: MenuBarSection,
        safeLayout: MenuBarSafeLayout
    ) async -> (MenuBarSeparatorFrames, MenuBarItemSlot)? {
        do {
            try await sleepForLayoutSettle()
        } catch {
            return nil
        }

        var previousMidX: CGFloat?
        let maxAttempts = (settleDelayNanoseconds == 0) ? 1 : 4

        for attempt in 0..<maxAttempts {
            guard !Task.isCancelled else { return nil }

            let frames = statusDriver.currentSeparatorFrames()
            let separatorsReady = frames.isSeparatorOrderValid
                && frames.hiddenSeparatorFrame != nil
                && (targetSection != .alwaysHidden || frames.alwaysHiddenSeparatorFrame != nil)

            let snapshot = scanner.scan(
                separatorFrames: frames,
                rules: settings.rules,
                isGovernanceEnabled: settings.isEnabled,
                isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
                safeLayout: safeLayout
            )
            if separatorsReady,
               let slot = snapshot.first(where: { $0.windowID == windowID })
                ?? snapshot.first(where: { $0.ruleKey == ruleKey && !$0.isMultiIconApp }) {
                if maxAttempts == 1 {
                    return (frames, slot)
                }
                if slot.visibility == .onScreen,
                   let previousMidX,
                   abs(previousMidX - slot.frame.midX) <= 1.0 {
                    return (frames, slot)
                }
                previousMidX = slot.frame.midX
            }

            if attempt + 1 < maxAttempts {
                do {
                    try await Task.sleep(nanoseconds: max(settleDelayNanoseconds / 2, 75_000_000))
                } catch {
                    return nil
                }
            }
        }

        guard !Task.isCancelled else { return nil }
        let finalFrames = statusDriver.currentSeparatorFrames()
        let finalSnapshot = scanner.scan(
            separatorFrames: finalFrames,
            rules: settings.rules,
            isGovernanceEnabled: settings.isEnabled,
            isAlwaysHiddenEnabled: settings.isAlwaysHiddenSectionEnabled,
            safeLayout: safeLayout
        )
        guard let slot = finalSnapshot.first(where: { $0.windowID == windowID })
            ?? finalSnapshot.first(where: { $0.ruleKey == ruleKey && !$0.isMultiIconApp }) else {
            return nil
        }
        return (finalFrames, slot)
    }

    // MARK: - 系统事件监听与自动刷新

    private func registerSystemObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        let launchObs = workspaceCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWorkspaceAppTopologyChanged(delayMs: 650, allowAutoReconcile: true)
            }
        }

        let terminateObs = workspaceCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWorkspaceAppTopologyChanged(delayMs: 350, allowAutoReconcile: false)
            }
        }

        let wakeObs = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWorkspaceAppTopologyChanged(delayMs: 1_000, allowAutoReconcile: true)
            }
        }

        let sleepObs = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelActiveOperation()
            }
        }

        workspaceObservers = [launchObs, terminateObs, wakeObs, sleepObs]

        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 显示器插拔或分辨率变化时立刻中止任何进行中的拖拽，防止坐标错乱
                if self.isReconciling {
                    self.cancelActiveOperation(
                        reasonFeedback: MenuBarGovernanceFeedback(
                            tone: .info,
                            message: self.localization.text("menubar_gov.feedback.screen_changed_cancelled")
                        )
                    )
                }
                self.scheduleDelayedRefresh(milliseconds: 400)
            }
        }

        notificationCenterObservers = [screenObs]
    }

    private func unregisterSystemObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        for observer in notificationCenterObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationCenterObservers.removeAll()
    }

    private func handleWorkspaceAppTopologyChanged(delayMs: Int, allowAutoReconcile: Bool) {
        delayedRefreshTask?.cancel()
        delayedRefreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(delayMs))
            } catch {
                return
            }
            guard let self, !self.isReconciling else { return }
            self.refreshItems()

            if allowAutoReconcile,
               self.settings.isEnabled,
               self.settings.autoReconcileEnabled,
               self.accessibilityChecker.isGranted,
               self.pendingReconcileCount > 0 {
                await self.applyAllPendingRules()
            }
        }
    }

    private func scheduleDelayedRefresh(milliseconds: Int) {
        guard settleDelayNanoseconds > 0 else {
            refreshItems()
            return
        }
        delayedRefreshTask?.cancel()
        delayedRefreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(milliseconds))
            } catch {
                return
            }
            guard let self, !self.isReconciling else { return }
            self.refreshItems()
        }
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
        guard settings.autoHideEnabled, visualState == .hiddenExpanded, !isReconciling else { return }
        let delay = settings.autoHideDelaySeconds
        autoHideTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self,
                  self.settings.autoHideEnabled,
                  self.visualState == .hiddenExpanded,
                  !self.isReconciling else {
                return
            }
            self.setVisualState(.collapsed, allowAutoHide: false)
            self.scheduleDelayedRefresh(milliseconds: 180)
        }
    }

    private func cancelAutoHideTimer() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    private func persistSettings() {
        store.save(settings)
    }

    private func sleepForLayoutSettle() async throws {
        guard settleDelayNanoseconds > 0 else { return }
        try await Task.sleep(nanoseconds: settleDelayNanoseconds)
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
        accessibilityChecker.isGranted && pendingReconcileCount > 0 && !isReconciling
    }
}
