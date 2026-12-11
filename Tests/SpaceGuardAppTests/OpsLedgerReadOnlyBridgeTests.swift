import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage
import SwiftUI
import XCTest

/// 主窗口 `.operations` 持久化 `FeatureLedger` 只读历史与内存对账快照适配器临时库集成验收测试。
final class OpsLedgerReadOnlyBridgeTests: XCTestCase {
    @MainActor
    func testEmptyLedgerDistinguishesUnavailableReconciliationFromVerifiedEmptyWithoutCreatingFiles() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let ledger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await ledger.close() } }

        // 1. 对账来源不可核实时绝不可报成「已核实为空」，必须进入 .failed(...)
        let unavailableVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "未核实对账来源测试",
                ledger: ledger,
                reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(
                    source: .unavailable(reason: "对账快照尚未核验，绝不伪装为空")
                )
            )
        )
        await unavailableVM.reload()
        guard case .failed = unavailableVM.state else {
            XCTFail("未核实对账来源必须 fail-closed 进入 .failed，实际：\(unavailableVM.state)")
            return
        }

        // 2. 显式注入已核验空白对账快照时返回 .verified([])，且读取前后目录无任何额外锁文件生成
        let dirSnapshotBefore = try context.directoryContents()
        let emptyVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "临时只读测试账本",
                ledger: ledger,
                reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(records: [])
            )
        )
        await emptyVM.reload()
        XCTAssertEqual(emptyVM.state, .verified([]))
        XCTAssertEqual(try context.directoryContents(), dirSnapshotBefore)
    }

    @MainActor
    func testCrossRestartPersistedOperationsLoadOncePerRefreshWithInjectedReconciliationSnapshot() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let op1ID = UUID(uuidString: "00000000-0000-0000-0000-000000000401") ?? UUID()
        let item1ID = UUID(uuidString: "00000000-0000-0000-0000-000000000411") ?? UUID()
        let op2ID = UUID(uuidString: "00000000-0000-0000-0000-000000000402") ?? UUID()
        let item2aID = UUID(uuidString: "00000000-0000-0000-0000-000000000421") ?? UUID()
        let item2bID = UUID(uuidString: "00000000-0000-0000-0000-000000000422") ?? UUID()

        // 独立写入会话持久化两条事务并关闭连接
        do {
            let writerLedger = try FeatureLedger(databaseURL: context.dbURL)
            let manifest1 = OperationManifest(
                id: op1ID,
                createdAt: fixedDate,
                operationType: .cleanup,
                items: [
                    OperationManifestItem(
                        id: item1ID,
                        identity: FileIdentity(volumeID: 1, fileID: 401),
                        canonicalPath: "/Synthetic/Users/preview/Library/Caches/com.example.op1/a.cache",
                        fileType: .regularFile,
                        logicalBytes: 4_096,
                        modifiedAt: fixedDate,
                        riskLevel: .r1,
                        ruleID: "ops.bridge.r1"
                    )
                ],
                estimatedReclaimableBytes: 4_096
            )
            try await writerLedger.storeOperationManifest(manifest1)
            try await writerLedger.recordOperationProgress(
                id: op1ID,
                outcomes: [
                    OperationItemOutcome(
                        itemID: item1ID,
                        status: .completed,
                        trashPath: "/Synthetic/Users/preview/.Trash/a.cache",
                        error: nil
                    )
                ],
                finalStatus: .completed,
                measuredFreedBytes: 4_096
            )

            let manifest2 = OperationManifest(
                id: op2ID,
                createdAt: fixedDate.addingTimeInterval(60),
                operationType: .cleanup,
                items: [
                    OperationManifestItem(
                        id: item2aID,
                        identity: FileIdentity(volumeID: 1, fileID: 402),
                        canonicalPath: "/Synthetic/Users/preview/Library/Caches/com.example.op2/b.cache",
                        fileType: .regularFile,
                        logicalBytes: 8_192,
                        modifiedAt: fixedDate,
                        riskLevel: .r1,
                        ruleID: "ops.bridge.r1"
                    ),
                    OperationManifestItem(
                        id: item2bID,
                        identity: FileIdentity(volumeID: 1, fileID: 403),
                        canonicalPath: "/Synthetic/Users/preview/Library/Logs/com.example.op2/c.log",
                        fileType: .regularFile,
                        logicalBytes: 2_048,
                        modifiedAt: fixedDate,
                        riskLevel: .r2,
                        ruleID: "ops.bridge.r2"
                    )
                ],
                estimatedReclaimableBytes: nil
            )
            try await writerLedger.storeOperationManifest(manifest2)
            try await writerLedger.recordOperationProgress(
                id: op2ID,
                outcomes: [
                    OperationItemOutcome(
                        itemID: item2aID,
                        status: .completed,
                        trashPath: "/Synthetic/Users/preview/.Trash/b.cache",
                        error: nil
                    ),
                    OperationItemOutcome(
                        itemID: item2bID,
                        status: .failed,
                        trashPath: nil,
                        error: "目标去向未决，等待核对"
                    )
                ],
                finalStatus: .partiallyCompleted,
                measuredFreedBytes: nil
            )
            try await writerLedger.close()
        }

        // 重开全新 FeatureLedger 并注入已验证内存对账快照执行只读加载
        let readerLedger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await readerLedger.close() } }

        let injectedPendingRecord = ReconciliationRecord(
            operationID: op2ID,
            itemID: item2bID,
            originalPath: "/Synthetic/Users/preview/Library/Logs/com.example.op2/c.log",
            trashPath: nil,
            state: .unresolvedDestination,
            errorReason: "模拟跨重启已核验内存未决对账记录",
            updatedAt: fixedDate.addingTimeInterval(61)
        )
        let countingSpy = CountingReconciliationProvider(
            wrapping: InMemoryOpsReconciliationSnapshotProvider(records: [injectedPendingRecord])
        )
        let provider = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读账本（跨重启重开）",
            ledger: readerLedger,
            reconciliationProvider: countingSpy
        )

        let vm = OpsReadOnlyHostViewModel()
        await vm.load(provider: provider)

        // 即使存在多条事务，单次刷新仅读取一次有界对账快照
        let readCalls = await countingSpy.loadCallCount
        XCTAssertEqual(readCalls, 1)

        guard case let .verified(entries) = vm.state else {
            XCTFail("跨重启加载应进入 verified，实际：\(vm.state)")
            return
        }
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].id, op2ID)
        XCTAssertEqual(entries[0].status, .partiallyCompleted)
        XCTAssertNil(entries[0].estimatedReclaimableBytes)
        XCTAssertNil(entries[0].actualFreedBytes)
        XCTAssertNil(entries[0].observedVolumeDeltaBytes)
        XCTAssertEqual(entries[0].pendingReconciliationRecords.count, 1)
        XCTAssertEqual(entries[0].pendingReconciliationRecords[0].state, .unresolvedDestination)

        XCTAssertEqual(entries[1].id, op1ID)
        XCTAssertEqual(entries[1].status, .completed)
        XCTAssertEqual(entries[1].estimatedReclaimableBytes, 4_096)
        XCTAssertEqual(entries[1].actualFreedBytes, 4_096)
        XCTAssertNil(entries[1].observedVolumeDeltaBytes)
        XCTAssertTrue(entries[1].pendingReconciliationRecords.isEmpty)
    }

    @MainActor
    func testOverBudgetSnapshotOutOfBoundsLimitAndClosedLedgerFailClosed() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let ledger = try FeatureLedger(databaseURL: context.dbURL)

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let twoRecords = [
            ReconciliationRecord(
                operationID: UUID(),
                itemID: UUID(),
                originalPath: "/Synthetic/Users/preview/a",
                trashPath: nil,
                state: .unresolvedDestination,
                errorReason: "pending-1",
                updatedAt: fixedDate
            ),
            ReconciliationRecord(
                operationID: UUID(),
                itemID: UUID(),
                originalPath: "/Synthetic/Users/preview/b",
                trashPath: nil,
                state: .unresolvedDestination,
                errorReason: "pending-2",
                updatedAt: fixedDate
            )
        ]
        let overBudgetVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "超限对账快照测试",
                ledger: ledger,
                reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(records: twoRecords),
                reconciliationLimit: 1
            )
        )
        await overBudgetVM.reload()
        guard case .failed = overBudgetVM.state else {
            XCTFail("未决对账记录超限时必须 fail-closed 进入 .failed，实际：\(overBudgetVM.state)")
            return
        }

        for badLimit in [0, -1, 501] {
            let badLimitVM = OpsReadOnlyHostViewModel(
                provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                    sourceLabel: "越界 limit 测试",
                    ledger: ledger,
                    reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(records: []),
                    operationLimit: badLimit
                )
            )
            await badLimitVM.reload()
            guard case .failed = badLimitVM.state else {
                XCTFail("operationLimit=\(badLimit) 必须 fail-closed 拒绝，实际：\(badLimitVM.state)")
                return
            }
        }

        try await ledger.close()
        let closedVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "已关闭账本测试",
                ledger: ledger,
                reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(records: [])
            )
        )
        await closedVM.reload()
        guard case .failed = closedVM.state else {
            XCTFail("已关闭账本刷新必须 fail-closed 进入 .failed，实际：\(closedVM.state)")
            return
        }
    }

    @MainActor
    func testOpsReadOnlyHostPageMountsWithTempLedgerProviderInBothLanguages() async throws {
        _ = NSApplication.shared

        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let ledger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await ledger.close() } }
        let provider = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读宿主页测试源",
            ledger: ledger,
            reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(records: [])
        )

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }

            let view = NSHostingView(
                rootView: OpsReadOnlyHostPage(
                    fdaChecker: fdaChecker,
                    localization: localization,
                    provider: provider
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

private actor CountingReconciliationProvider: OpsReadOnlyReconciliationSnapshotProviding {
    private let wrapped: any OpsReadOnlyReconciliationSnapshotProviding
    private(set) var loadCallCount: Int = 0

    init(wrapping wrapped: any OpsReadOnlyReconciliationSnapshotProviding) {
        self.wrapped = wrapped
    }

    func loadPendingReconciliationSnapshot(maxRecords: Int) async throws -> [ReconciliationRecord] {
        loadCallCount += 1
        return try await wrapped.loadPendingReconciliationSnapshot(maxRecords: maxRecords)
    }
}

private struct TempOpsLedgerContext {
    let directoryURL: URL
    let dbURL: URL

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOpsLedgerBridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directoryURL = dir
        self.dbURL = dir.appendingPathComponent("ledger.sqlite", isDirectory: false)
    }

    func directoryContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directoryURL.path).sorted()
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}
