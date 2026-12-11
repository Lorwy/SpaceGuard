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
    func testEmptyLedgerDoesNotCreateLockFilesOrDirectoriesAndRequiresExplicitEmptyPolicy() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let ledger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await ledger.close() } }

        // 对账文件所在子目录尚未创建时，只读读取绝不可创建该目录或 .lock 文件，且默认（allowMissingFileAsEmpty == false）必须报不可用
        let missingSubdirJournalURL = context.directoryURL
            .appendingPathComponent("missing-subdir", isDirectory: true)
            .appendingPathComponent("ledger.sqlite.reconciliation.json", isDirectory: false)
        let strictVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "缺失对账文件测试",
                ledger: ledger,
                reconciliationProvider: ReadOnlyFileReconciliationSnapshotProvider(
                    journalURL: missingSubdirJournalURL,
                    allowMissingFileAsEmpty: false
                )
            )
        )
        await strictVM.reload()
        guard case .failed = strictVM.state else {
            XCTFail("未证实无对账文件时绝不可把未知当空，实际：\(strictVM.state)")
            return
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingSubdirJournalURL.deletingLastPathComponent().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.lockURL.path))

        // 显式允许无对账文件空态时加载返回 .verified([])，且仍绝不创建 .lock 文件
        let dirSnapshotBefore = try context.directoryContents()
        let emptyVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "临时只读测试账本",
                ledger: ledger,
                reconciliationProvider: ReadOnlyFileReconciliationSnapshotProvider(
                    journalURL: context.journalURL,
                    allowMissingFileAsEmpty: true
                )
            )
        )
        await emptyVM.reload()
        XCTAssertEqual(emptyVM.state, .verified([]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.lockURL.path))
        XCTAssertEqual(try context.directoryContents(), dirSnapshotBefore)
    }

    @MainActor
    func testCrossRestartPersistedOperationsLoadOncePerRefreshWithoutCreatingLockFile() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let op1ID = UUID(uuidString: "00000000-0000-0000-0000-000000000401") ?? UUID()
        let item1ID = UUID(uuidString: "00000000-0000-0000-0000-000000000411") ?? UUID()
        let op2ID = UUID(uuidString: "00000000-0000-0000-0000-000000000402") ?? UUID()
        let item2aID = UUID(uuidString: "00000000-0000-0000-0000-000000000421") ?? UUID()
        let item2bID = UUID(uuidString: "00000000-0000-0000-0000-000000000422") ?? UUID()

        // 独立写入会话持久化两条事务与一条未决对账记录，随后清理写锁文件模拟干净只读重启现场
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
            try? FileManager.default.removeItem(at: context.lockURL)
        }

        // 重开只读加载并记录读取前目录内容：只读读取绝不重新生成 .lock 文件
        let readerLedger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await readerLedger.close() } }
        let fileProvider = ReadOnlyFileReconciliationSnapshotProvider(journalURL: context.journalURL)
        let countingSpy = CountingReconciliationProvider(wrapping: fileProvider)

        let provider = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读账本（跨重启重开）",
            ledger: readerLedger,
            reconciliationProvider: countingSpy
        )

        let vm = OpsReadOnlyHostViewModel()
        await vm.load(provider: provider)

        // 关键核验：即使存在多条事务，一次刷新仅加载解析一次对账快照，且绝未生成 .lock 文件
        let readCalls = await countingSpy.loadCallCount
        XCTAssertEqual(readCalls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.lockURL.path))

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
    func testCorruptedJournalOverBudgetSnapshotOutOfBoundsLimitAndClosedLedgerFailClosed() async throws {
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }

        let ledger = try FeatureLedger(databaseURL: context.dbURL)

        // 1. 对账日志损坏时，即使账本为空也必须进入 .failed(...)
        try Data("{not-valid-json".utf8).write(to: context.journalURL)
        let corruptedVM = OpsReadOnlyHostViewModel(
            provider: FeatureLedgerOpsReadOnlyHistoryProvider(
                sourceLabel: "损坏对账日志测试",
                ledger: ledger,
                reconciliationProvider: ReadOnlyFileReconciliationSnapshotProvider(journalURL: context.journalURL)
            )
        )
        await corruptedVM.reload()
        guard case .failed = corruptedVM.state else {
            XCTFail("损坏对账日志必须 fail-closed 进入 .failed，实际：\(corruptedVM.state)")
            return
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.lockURL.path))

        // 2. 内存/文件对账快照条数超出单次加载上限时，必须明确报不可用（绝不截断伪装完整）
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

        // 3. 越界 operationLimit 与关库后行为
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
    let journalURL: URL
    let lockURL: URL

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOpsLedgerBridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directoryURL = dir
        self.dbURL = dir.appendingPathComponent("ledger.sqlite", isDirectory: false)
        let journal = ReconciliationJournal.defaultURL(forDatabaseURL: self.dbURL)
        self.journalURL = journal
        self.lockURL = journal.appendingPathExtension("lock")
    }

    func directoryContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directoryURL.path).sorted()
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}
