import AppKit
import Foundation
import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

/// 设置页 AI 面板自然语言只读筛选（NLQuery）纯内存演练宿主页单元测试。
final class NLQueryReadOnlyHostTests: XCTestCase {
    @MainActor
    func testDefaultsToDisabledAndEnablingRunsValidFilterWithBoundedPagination() async {
        let vm = NLQueryReadOnlyHostViewModel()
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.outcome)
        XCTAssertNil(vm.errorMessage)

        // 1. 默认关闭时运行返回固定脱敏关闭提示
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.outcome)
        XCTAssertEqual(vm.errorMessage, NLQueryExecutionError.featureDisabled.message(locale: .zhHans))

        // 2. 显式开启后运行缓存查询（完整合成索引有 5 条 >= 1 GiB 缓存，per-page 3 条）
        await vm.setEnabled(true)
        XCTAssertTrue(vm.isEnabled)
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.errorMessage)

        guard case let .matched(page1) = vm.outcome else {
            return XCTFail("启用后合法查询应返回第一页命中结果，实际为：\(String(describing: vm.outcome))")
        }
        XCTAssertEqual(page1.totalMatchedInSnapshot, 5)
        XCTAssertEqual(page1.items.count, 3)
        XCTAssertEqual(page1.offset, 0)
        XCTAssertTrue(page1.hasMoreWithinLimit)

        // 3. 翻至第二页，再翻回第一页
        await vm.goToNextPage(locale: .zhHans)
        guard case let .matched(page2) = vm.outcome else {
            return XCTFail("第二页应命中剩余 2 条")
        }
        XCTAssertEqual(page2.items.count, 2)
        XCTAssertEqual(page2.offset, 3)
        XCTAssertFalse(page2.hasMoreWithinLimit)

        await vm.goToPreviousPage(locale: .zhHans)
        guard case let .matched(backToPage1) = vm.outcome else {
            return XCTFail("返回上一页应回到第一页")
        }
        XCTAssertEqual(backToPage1.offset, 0)
        XCTAssertEqual(backToPage1.items.count, 3)

        // 4. 关闭后旧结果立即清空
        await vm.setEnabled(false)
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.outcome)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.currentOffset, 0)
    }

    @MainActor
    func testMutatingQueryPermissionGapAndEmptyStoreAreReportedHonestly() async {
        let vm = NLQueryReadOnlyHostViewModel()
        await vm.setEnabled(true)

        // 1. 写意图拒绝且固定脱敏报错不回显用户输入
        await vm.applyPresetQuery("删除 /Users/secret/private.db", locale: .zhHans)
        XCTAssertNil(vm.outcome)
        let rejectionMessage = vm.errorMessage ?? ""
        XCTAssertFalse(rejectionMessage.isEmpty)
        XCTAssertFalse(rejectionMessage.contains("secret"))

        // 2. 权限缺口数据集应保留 coverage == .partialPermissionGap
        vm.selectedDataset = .permissionGapSample
        await vm.applyPresetQuery("list caches and limit 10", locale: .en)
        guard case let .matched(gapPage) = vm.outcome else {
            return XCTFail("权限缺口数据集应返回带缺口标注的命中结果")
        }
        XCTAssertEqual(gapPage.coverage, .partialPermissionGap)

        // 3. 空存储数据集应诚实返回 .emptyNoStoredData
        vm.selectedDataset = .emptyStoreSample
        await vm.applyPresetQuery("list caches", locale: .en)
        XCTAssertEqual(vm.outcome, .emptyNoStoredData)
    }

    @MainActor
    func testEditingQueryTextClearsResultsResetsOffsetAndDiscardsInFlightQuery() async throws {
        let vm = NLQueryReadOnlyHostViewModel()
        await vm.setEnabled(true)

        // 1. 先执行多页查询并翻至第二页
        await vm.runQuery(locale: .zhHans)
        guard case let .matched(page1) = vm.outcome else {
            return XCTFail("首页应命中")
        }
        XCTAssertTrue(page1.hasMoreWithinLimit)

        await vm.goToNextPage(locale: .zhHans)
        XCTAssertEqual(vm.currentOffset, NLQueryReadOnlyHostViewModel.defaultPageSize)
        XCTAssertNotNil(vm.outcome)

        // 2. 编辑查询文本：立即清空旧结果与错误，并将分页偏移归零，防止下一页复用旧偏移
        vm.queryText = "列出开发构建产物 且 最多10条"
        XCTAssertNil(vm.outcome)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.currentOffset, 0)

        await vm.goToNextPage(locale: .zhHans)
        XCTAssertNil(vm.outcome, "清空旧结果后直接点下一页不得触发陈旧分页")

        await vm.runQuery(locale: .zhHans)
        guard case let .matched(newResult) = vm.outcome else {
            return XCTFail("重新执行新查询应从 offset 0 返回结果")
        }
        XCTAssertEqual(newResult.offset, 0)
        XCTAssertEqual(newResult.totalMatchedInSnapshot, 1)

        // 3. 在途异步查询期间编辑查询文本：立即取消并丢弃迟到结果（使用确定性挂起提供器，零固定 sleep）
        let provider = SuspendingNLQueryIndexProvider(
            snapshot: NLQuerySyntheticDataset.completeSample.snapshot(
                evaluatedAt: NLQueryReadOnlyHostViewModel.fixedEvaluatedAt
            )
        )
        let injectedVM = NLQueryReadOnlyHostViewModel(indexProvider: provider)
        await injectedVM.setEnabled(true)
        injectedVM.queryText = "list caches and limit 10"

        let inFlightTask = Task { @MainActor in
            await injectedVM.runQuery(locale: .zhHans)
        }
        try await provider.waitUntilLoadEntered()
        XCTAssertTrue(injectedVM.isRunning)

        injectedVM.queryText = "list logs"
        XCTAssertFalse(injectedVM.isRunning)
        XCTAssertNil(injectedVM.outcome)

        provider.resumeLoad()
        await inFlightTask.value

        XCTAssertNil(injectedVM.outcome, "在途编辑后旧查询迟到返回不得展示在新文本下")
        XCTAssertFalse(injectedVM.isRunning)
    }

    @MainActor
    func testRapidConcurrentSetEnabledConvergesExecutorStateToLatestValue() async throws {
        // 使用可控同步门确定性制造「旧意图延后完成、新意图先完成」的交错调度
        let sample = NLQuerySyntheticDataset.completeSample.snapshot(
            evaluatedAt: NLQueryReadOnlyHostViewModel.fixedEvaluatedAt
        )
        let provider = SuspendingNLQueryIndexProvider(snapshot: sample)
        let gateController = SetEnabledInterleavingGate()
        let vm = NLQueryReadOnlyHostViewModel(
            indexProvider: provider,
            onBeforeApplyExecutorEnabled: { desired in
                await gateController.waitIfIntercepted(desired: desired)
            }
        )

        // 1. 先发出旧意图 true 并确定性等待其已进入 setEnabled(true) 挂起
        await gateController.interceptNext(desired: true)
        let staleTrueTask = Task { await vm.setEnabled(true) }
        try await gateController.waitUntilInterceptedEntered(desired: true)

        // 2. 再发出最新意图 false（不拦截，使其先于旧意图完成执行器写入）
        let latestFalseTask = Task { await vm.setEnabled(false) }
        await latestFalseTask.value
        XCTAssertFalse(vm.isEnabled)

        // 3. 放行延后的旧意图 true：因开关意图代次已过期，直接丢弃而不覆写执行器
        await gateController.releaseIntercepted(desired: true)
        await staleTrueTask.value

        XCTAssertFalse(vm.isEnabled)
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.outcome)
        XCTAssertEqual(vm.errorMessage, NLQueryExecutionError.featureDisabled.message(locale: .zhHans))

        // 4. 反向验证：旧关闭 false 延后完成、最新开启 true 先完成，且紧接着在途执行合法查询；
        // 旧关闭在查询加载挂起期间才放行，绝不能拒绝或因递增 enabledGeneration 而误杀该查询
        await gateController.interceptNext(desired: false)
        let staleFalseTask = Task { await vm.setEnabled(false) }
        try await gateController.waitUntilInterceptedEntered(desired: false)

        let latestTrueTask = Task { await vm.setEnabled(true) }
        await latestTrueTask.value
        XCTAssertTrue(vm.isEnabled)

        // 在最新开启返回后、放行旧关闭前发起只读查询并等待其进入索引加载挂起
        vm.queryText = "list caches and limit 10"
        let inFlightQueryTask = Task { @MainActor in
            await vm.runQuery(locale: .zhHans)
        }
        try await provider.waitUntilLoadEntered()
        XCTAssertTrue(vm.isRunning)

        // 放行延后的旧关闭 false -> 按意图代次丢弃，不影响在途查询
        await gateController.releaseIntercepted(desired: false)
        await staleFalseTask.value
        XCTAssertTrue(vm.isEnabled)

        // 同值点击开启（true -> true）同样不得取消或清空正在执行的合法查询
        await vm.setEnabled(true)
        XCTAssertTrue(vm.isRunning)

        // 放行索引加载 -> 该次只读查询必须完整命中，不被旧关闭或同值点击拒绝/丢弃
        provider.resumeLoad()
        await inFlightQueryTask.value

        XCTAssertFalse(vm.isRunning)
        XCTAssertNil(vm.errorMessage)
        if case let .matched(page) = vm.outcome {
            XCTAssertFalse(page.items.isEmpty)
        } else {
            XCTFail("最新开启后发起的在途查询不得被延后的旧关闭或同值点击影响，实际结果：\(String(describing: vm.outcome))")
        }

        // 5. 直接验证 NLQueryReadOnlyExecutor 按严格单调 intentGeneration 丢弃过期或同代次写入
        let directExecutor = NLQueryReadOnlyExecutor(indexProvider: provider, isEnabled: false)
        await directExecutor.setEnabled(true, intentGeneration: 2)
        await directExecutor.setEnabled(false, intentGeneration: 2) // 同代次重放 -> 丢弃
        await directExecutor.setEnabled(false, intentGeneration: 1) // 过期代次 -> 丢弃
        let stillEnabled = await directExecutor.isFeatureEnabled()
        XCTAssertTrue(stillEnabled)
    }

    @MainActor
    func testBoundedNLQueryGatesCleanUpOnCancelAndTimeoutIncludingPreCompletedRegistration() async throws {
        let sample = NLQuerySyntheticDataset.emptyStoreSample.snapshot(
            evaluatedAt: NLQueryReadOnlyHostViewModel.fixedEvaluatedAt
        )
        // 1. 挂起加载自身在未获 resumeLoad() 时能在超时后单次结束，绝不永久挂死
        let timedOutProvider = SuspendingNLQueryIndexProvider(snapshot: sample, loadTimeoutSeconds: 0.05)
        do {
            _ = try await timedOutProvider.loadReadOnlySnapshot(maxRecords: 10)
            XCTFail("未调用 resumeLoad 时有限超时必须抛出错误")
        } catch is NLQueryWaitTimeoutError {
            // 期望快速超时退出
        }
        // 超时后晚到的 resumeLoad 绝不二次恢复或崩溃
        timedOutProvider.resumeLoad()

        // 2. 外层任务取消也能立刻单次结束挂起加载并清理
        let cancelledProvider = SuspendingNLQueryIndexProvider(snapshot: sample, loadTimeoutSeconds: 2.0)
        let loadTask = Task {
            try await cancelledProvider.loadReadOnlySnapshot(maxRecords: 10)
        }
        try await cancelledProvider.waitUntilLoadEntered()
        loadTask.cancel()
        do {
            _ = try await loadTask.value
            XCTFail("取消时必须抛出错误结束挂起加载")
        } catch is CancellationError {
            // 期望立即退出
        }

        // 3. 取消/超时先于登记的纯替身确定性回归：晚到的 register 必须立即得到终态错误
        let preCancelledGate = BoundedNLQueryGate<Void>()
        preCancelledGate.complete(with: .failure(CancellationError()))
        do {
            try await withCheckedThrowingContinuation { cont in
                preCancelledGate.register(cont)
            }
            XCTFail("取消先于登记时晚到 register 必须立即抛出 CancellationError")
        } catch is CancellationError {
            // 期望立即返回终态
        }
        preCancelledGate.complete(with: .success(()))
    }

    @MainActor
    func testSyntheticStoreRejectsStaleEpochDatasetOverwrite() async throws {
        let store = SyntheticNLQueryIndexStore(evaluatedAt: NLQueryReadOnlyHostViewModel.fixedEvaluatedAt)
        await store.setDataset(.emptyStoreSample, epoch: 3)
        await store.setDataset(.completeSample, epoch: 1)

        let current = await store.currentDataset()
        XCTAssertEqual(current, .emptyStoreSample)
        let snapshot = try await store.loadReadOnlySnapshot(maxRecords: 20)
        XCTAssertTrue(snapshot.records.isEmpty)
    }

    @MainActor
    func testAIInterpreterSettingsHostNLQuerySubSectionMountsOffscreenInBothLanguages() async {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let aiVM = AIInterpreterSettingsHostView.makeOfflineViewModel(locale: .zhHans)
        let nlVM = NLQueryReadOnlyHostViewModel()
        await nlVM.setEnabled(true)
        await nlVM.runQuery(locale: .zhHans)

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }

            let view = NSHostingView(
                rootView: AIInterpreterSettingsHostView(
                    localization: localization,
                    viewModel: aiVM,
                    initialSubSection: .nlQueryReadOnlyFilter,
                    nlQueryViewModel: nlVM
                )
                .environment(\.locale, localization.locale)
            )
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
        }
    }
}

private struct NLQueryWaitTimeoutError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class BoundedNLQueryGate<Value: Sendable>: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Value, Error>)
        case completed(Result<Value, Error>)
    }

    private let lock = NSLock()
    private var state: State = .pending

    func register(_ continuation: CheckedContinuation<Value, Error>) {
        let immediate: Result<Value, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                return nil
            case .completed(let result):
                return result
            }
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func complete(with result: Result<Value, Error>) {
        let continuation: CheckedContinuation<Value, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .completed(result)
                return nil
            case .waiting(let cont):
                state = .completed(result)
                return cont
            case .completed:
                return nil
            }
        }
        continuation?.resume(with: result)
    }
}

private func awaitBoundedGate<Value: Sendable>(
    gate: BoundedNLQueryGate<Value>,
    timeoutMessage: String,
    timeoutSeconds: TimeInterval,
    onTerminate: @escaping @Sendable () -> BoundedNLQueryGate<Value>?
) async throws -> Value {
    try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    gate.register(cont)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                let error = NLQueryWaitTimeoutError(message: "\(timeoutMessage)（\(timeoutSeconds)s）")
                let target = onTerminate() ?? gate
                target.complete(with: .failure(error))
                throw error
            }
            guard let first = try await group.next() else {
                throw NLQueryWaitTimeoutError(message: timeoutMessage)
            }
            group.cancelAll()
            return first
        }
    } onCancel: {
        let target = onTerminate() ?? gate
        target.complete(with: .failure(CancellationError()))
    }
}

private actor SetEnabledInterleavingGate {
    private var interceptedDesired: Bool?
    private var enteredDesired: Bool?
    private var enteredWaiter: (desired: Bool, gate: BoundedNLQueryGate<Void>)?
    private var releaseGate: BoundedNLQueryGate<Void>?

    func interceptNext(desired: Bool) {
        interceptedDesired = desired
        enteredDesired = nil
        enteredWaiter = nil
        releaseGate = BoundedNLQueryGate<Void>()
    }

    func waitIfIntercepted(desired: Bool) async {
        guard interceptedDesired == desired, let releaseGate else { return }
        interceptedDesired = nil
        enteredDesired = desired
        if let waiter = enteredWaiter, waiter.desired == desired {
            enteredWaiter = nil
            waiter.gate.complete(with: .success(()))
        }
        _ = try? await awaitBoundedGate(
            gate: releaseGate,
            timeoutMessage: "等待放行 setEnabled(\(desired)) 超时",
            timeoutSeconds: 2.0,
            onTerminate: { releaseGate }
        )
    }

    func waitUntilInterceptedEntered(desired: Bool, timeoutSeconds: TimeInterval = 2.0) async throws {
        if enteredDesired == desired { return }
        let gate = BoundedNLQueryGate<Void>()
        enteredWaiter = (desired: desired, gate: gate)
        try await awaitBoundedGate(
            gate: gate,
            timeoutMessage: "等待 setEnabled(\(desired)) 进入拦截点超时",
            timeoutSeconds: timeoutSeconds,
            onTerminate: { gate }
        )
    }

    func releaseIntercepted(desired: Bool) {
        _ = desired
        releaseGate?.complete(with: .success(()))
    }
}

private final class SuspendingNLQueryIndexProvider: NLQueryReadOnlyIndexProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let snapshot: NLQueryIndexSnapshot
    private let loadTimeoutSeconds: TimeInterval
    private var hasEnteredLoad = false
    private var loadGate: (id: UUID, gate: BoundedNLQueryGate<NLQueryIndexSnapshot>)?
    private var enteredWaiters: [(id: UUID, gate: BoundedNLQueryGate<Void>)] = []

    init(snapshot: NLQueryIndexSnapshot, loadTimeoutSeconds: TimeInterval = 2.0) {
        self.snapshot = snapshot
        self.loadTimeoutSeconds = loadTimeoutSeconds
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        _ = maxRecords
        let gateID = UUID()
        let gate = BoundedNLQueryGate<NLQueryIndexSnapshot>()
        let waiters = lock.withLock { () -> [BoundedNLQueryGate<Void>] in
            hasEnteredLoad = true
            loadGate = (id: gateID, gate: gate)
            let ready = enteredWaiters.map(\.gate)
            enteredWaiters.removeAll()
            return ready
        }
        waiters.forEach { $0.complete(with: .success(())) }

        return try await awaitBoundedGate(
            gate: gate,
            timeoutMessage: "等待 NLQuery 挂起加载恢复超时",
            timeoutSeconds: loadTimeoutSeconds,
            onTerminate: { [self] in
                lock.withLock {
                    guard loadGate?.id == gateID else { return nil }
                    let current = loadGate?.gate
                    loadGate = nil
                    return current
                }
            }
        )
    }

    func waitUntilLoadEntered(timeoutSeconds: TimeInterval = 2.0) async throws {
        let waiterID = UUID()
        let gate = BoundedNLQueryGate<Void>()
        let alreadyEntered = lock.withLock { () -> Bool in
            if hasEnteredLoad { return true }
            enteredWaiters.append((id: waiterID, gate: gate))
            return false
        }
        if alreadyEntered { return }

        try await awaitBoundedGate(
            gate: gate,
            timeoutMessage: "等待 NLQuery 索引加载进入超时",
            timeoutSeconds: timeoutSeconds,
            onTerminate: { [self] in removeWaiter(id: waiterID) }
        )
    }

    func resumeLoad() {
        let gate = lock.withLock { () -> BoundedNLQueryGate<NLQueryIndexSnapshot>? in
            let current = loadGate?.gate
            loadGate = nil
            return current
        }
        gate?.complete(with: .success(snapshot))
    }

    private func removeWaiter(id: UUID) -> BoundedNLQueryGate<Void>? {
        lock.withLock {
            guard let idx = enteredWaiters.firstIndex(where: { $0.id == id }) else { return nil }
            return enteredWaiters.remove(at: idx).gate
        }
    }
}
