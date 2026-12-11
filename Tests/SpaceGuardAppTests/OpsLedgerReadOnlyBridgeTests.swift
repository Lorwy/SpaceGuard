import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage
import SwiftUI
import XCTest

/// 主窗口 `.operations` 持久化 `FeatureLedger` 只读历史与对账适配器临时库集成验收测试。
final class OpsLedgerReadOnlyBridgeTests: XCTestCase {
    @MainActor
    func testEmptyLedgerLoadsVerifiedEmptyWithoutMutatingOrExposingExecutionControls() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let ledger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await ledger.close() } }

        let journal = ReconciliationJournal(journalURL: context.journalURL)
        let provider = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读测试账本",
            ledger: ledger,
            reconciliationJournal: journal
        )
        let vm = OpsReadOnlyHostViewModel(provider: provider)
        XCTAssertEqual(vm.state, .unselected)

        await vm.reload()
        XCTAssertEqual(vm.state, .verified([]))
        XCTAssertEqual(vm.activeSourceLabel, "临时只读测试账本")
    }

    @MainActor
    func testCrossRestartPersistedOperationsAndPendingReconciliationRestoreFaithfully() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let op1ID = UUID(uuidString: "00000000-0000-0000-0000-000000000401") ?? UUID()
        let item1ID = UUID(uuidString: "00000000-0000-0000-0000-000000000411") ?? UUID()
        let op2ID = UUID(uuidString: "00000000-0000-0000-0000-000000000402") ?? UUID()
        let item2aID = UUID(uuidString: "00000000-0000-0000-0000-000000000421") ?? UUID()
        let item2bID = UUID(uuidString: "00000000-0000-0000-0000-000000000422") ?? UUID()

        // 使用独立写入会话持久化两条事务与一条未决对账记录，随后关闭写入连接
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

            let writerJournal = ReconciliationJournal(journalURL: context.journalURL)
            try writerJournal.markPendingReconciliation(
                operationID: op2ID,
                itemID: item2bID,
                originalPath: "/Synthetic/Users/preview/Library/Logs/com.example.op2/c.log",
                state: .unresolvedDestination,
                trashPath: nil,
                errorReason: "模拟跨重启未决对账记录",
                at: fixedDate.addingTimeInterval(61)
            )
            try await writerLedger.close()
        }

        // 重开全新 FeatureLedger 与配套 ReconciliationJournal 执行只读加载
        let readerLedger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await readerLedger.close() } }
        let readerJournal = ReconciliationJournal(journalURL: context.journalURL)
        let provider = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读账本（跨重启重开）",
            ledger: readerLedger,
            reconciliationJournal: readerJournal
        )

        let vm = OpsReadOnlyHostViewModel()
        await vm.load(provider: provider)

        guard case let .verified(entries) = vm.state else {
            XCTFail("跨重启加载应进入 verified，实际：\(vm.state)")
            return
        }
        XCTAssertEqual(entries.count, 2)
        // recentOperations 按时间倒序返回，因此 op2 在前、op1 在后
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
    func testCorruptedJournalOutOfBoundsLimitAndClosedLedgerFailClosed() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let ledger = try FeatureLedger(databaseURL: context.dbURL)
        let journal = ReconciliationJournal(journalURL: context.journalURL)

        // 1. 对账日志损坏时，即使账本为空也必须进入 .failed(...)
        try Data("{not-valid-json".utf8).write(to: context.journalURL)
        let corruptedVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "损坏对账日志测试",
                ledger: ledger,
                reconciliationJournal: journal
            )
        )
        await corruptedVM.reload()
        guard case .failed = corruptedVM.state else {
            XCTFail("损坏对账日志必须 fail-closed 进入 .failed，实际：\(corruptedVM.state)")
            return
        }

        // 清理损坏日志后，验证越界 limit 与关库后行为
        try? FileManager.default.removeItem(at: context.journalURL)
        for badLimit in [0, -1, 501] {
            let badLimitVM = OpsReadOnlyHostViewModel(
                provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                    sourceLabel: "越界 limit 测试",
                    ledger: ledger,
                    reconciliationJournal: journal,
                    limit: badLimit
                )
            )
            await badLimitVM.reload()
            guard case .failed = badLimitVM.state else {
                XCTFail("limit=\(badLimit) 必须 fail-closed 拒绝，实际：\(badLimitVM.state)")
                return
            }
        }

        try await ledger.close()
        let closedVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "已关闭账本测试",
                ledger: ledger,
                reconciliationJournal: journal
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
        let journal = ReconciliationJournal(journalURL: context.journalURL)
        let provider = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读宿主页测试源",
            ledger: ledger,
            reconciliationJournal: journal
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

private struct TempOpsLedgerContext {
    let directoryURL: URL
    let dbURL: URL
    let journalURL: URL

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOpsLedgerBridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directoryURL = dir
        self.dbURL = dir.appendingPathComponent("ledger.sqlite", isDirectory: false)
        self.journalURL = ReconciliationJournal.defaultURL(forDatabaseURL: self.dbURL)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}
