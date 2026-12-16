import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage
import SQLite3
import SwiftUI
import Vision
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
    func testEmptyLedgerWithPendingReconciliationDeclinesEmptyHistoryInTheRealBilingualHost() async throws {
        _ = NSApplication.shared
        let context = try TempOpsLedgerContext()
        defer { context.cleanup() }
        let ledger = try FeatureLedger(databaseURL: context.dbURL)
        defer { Task { try? await ledger.close() } }
        let directoryBefore = try context.directoryContents()
        let observationPath = "/Synthetic/Unmatched.cache"
        let pending = ReconciliationRecord(
            operationID: UUID(),
            itemID: UUID(),
            originalPath: observationPath,
            trashPath: nil,
            state: .unresolvedUndo,
            errorReason: nil,
            updatedAt: Date(timeIntervalSince1970: 1_765_000_000)
        )
        let provider = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读测试账本",
            ledger: ledger,
            reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(records: [pending])
        )
        let model = OpsReadOnlyHostViewModel(provider: provider)
        await model.reload()
        guard case let .failed(reason) = model.state else {
            return XCTFail("有未决证据但无历史不能显示已核验为空，实际：\(model.state)")
        }
        XCTAssertFalse(reason.contains(observationPath))
        XCTAssertFalse(reason.contains(pending.operationID.uuidString))
        XCTAssertFalse(reason.contains(pending.itemID.uuidString))
        XCTAssertEqual(model.evidenceMismatch, .emptyHistoryWithPendingReconciliation)

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let page = OpsReadOnlyHostPage(localization: localization, viewModel: model)
        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            XCTAssertEqual(page.failureDisclosure, pref == .en
                ? "Operation history is unavailable: the ledger returned no operations, but the reconciliation snapshot has pending records."
                : "事务历史不可用：账本未返回事务，但对账快照仍有未决记录。")
            let host = NSHostingView(rootView: page)
            host.frame = NSRect(x: 0, y: 0, width: 980, height: 800)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
            XCTAssertNil(host.window)
        }

        let bothEmpty = FeatureLedgerOpsReadOnlyHistoryProvider(
            sourceLabel: "临时只读测试账本",
            ledger: ledger,
            reconciliationProvider: InMemoryOpsReconciliationSnapshotProvider(records: [])
        )
        await model.load(provider: bothEmpty)
        XCTAssertEqual(model.state, .verified([]))
        XCTAssertNil(model.evidenceMismatch)
        XCTAssertNil(page.failureDisclosure)
        XCTAssertEqual(try context.directoryContents(), directoryBefore)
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
    func testLocalOperationsLedgerUnavailableLeavesLegacyFixtureSchemaAndBytesUntouchedAndNeverCreatesMissingDB() async throws {
        _ = NSApplication.shared
        // 1. 缺失私有账本目录：冷读返回「未创建」且绝不创建数据库文件或父目录
        let missingSupport = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("spaceguard-missing-ops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: missingSupport, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: missingSupport) }

        let missingProvider = LocalOperationsLedgerProvider(scope: .uninstall, applicationSupportURL: missingSupport)
        let missingVM = OpsReadOnlyHostViewModel(provider: missingProvider)
        await missingVM.reload()
        XCTAssertEqual(missingVM.state, .verified([]))
        XCTAssertTrue(missingVM.isLocalLedgerNotCreated)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: missingSupport.path).isEmpty, "账本不存在时绝不主动创建子目录或数据库")

        // 默认未注入 provider 的 OpsReadOnlyHostPage 保持未读取状态，不触发建库
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let defaultPage = OpsReadOnlyHostPage(
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)),
            localization: localization,
            localApplicationSupportURL: missingSupport
        )
        let defaultHost = NSHostingView(rootView: defaultPage)
        defaultHost.frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        defaultHost.layoutSubtreeIfNeeded()
        XCTAssertNil(defaultHost.window)

        // 2. 已有旧版 SQLite 夹具：验证 schema 与字节完全不变、目录无 -wal/-shm/.lock 产生
        let tempSupport = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("spaceguard-legacy-ops-\(UUID().uuidString)", isDirectory: true)
        let scopeDir = tempSupport.appendingPathComponent(LocalOperationLedgerScope.uninstall.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: scopeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(chmod(tempSupport.path, 0o700), 0)
        XCTAssertEqual(chmod(scopeDir.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: tempSupport) }

        let legacyURL = scopeDir.appendingPathComponent(LocalOperationLedgerScope.databaseFileName)
        var writerHandle: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(legacyURL.path, &writerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil),
            SQLITE_OK
        )
        let setupSQL = """
        PRAGMA user_version = 1;
        CREATE TABLE legacy_marker (id INTEGER PRIMARY KEY, note TEXT NOT NULL);
        INSERT INTO legacy_marker (id, note) VALUES (1, 'preserve-me');
        """
        XCTAssertEqual(sqlite3_exec(writerHandle, setupSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(writerHandle)
        writerHandle = nil

        let rawBytesBefore = try Data(contentsOf: legacyURL)
        let dirContentsBefore = try FileManager.default.contentsOfDirectory(atPath: scopeDir.path).sorted()

        let legacyProvider = LocalOperationsLedgerProvider(scope: .uninstall, applicationSupportURL: tempSupport)
        do {
            _ = try await legacyProvider.loadReadOnlyHistory()
            XCTFail("绝不允许对旧版夹具执行读写迁移打开")
        } catch let mismatch as OpsReadOnlyEvidenceMismatch {
            XCTAssertEqual(mismatch, .localLedgerUnavailable)
        }
        let legacyVM = OpsReadOnlyHostViewModel(provider: legacyProvider)
        await legacyVM.reload()
        guard case .failed = legacyVM.state else {
            return XCTFail("旧版夹具加载必须 fail-closed 进入 .failed，实际：\(legacyVM.state)")
        }
        XCTAssertEqual(legacyVM.evidenceMismatch, .localLedgerUnavailable)

        // 字节级与目录级零变更校验
        XCTAssertEqual(try Data(contentsOf: legacyURL), rawBytesBefore)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scopeDir.path).sorted(), dirContentsBefore)

        // 使用 SQLITE_OPEN_READONLY 校验 schema 与记录完好未迁移
        var readerHandle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(legacyURL.path, &readerHandle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let readerHandle { sqlite3_close_v2(readerHandle) } }

        var versionStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(readerHandle, "PRAGMA user_version;", -1, &versionStmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(versionStmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(versionStmt, 0), 1)
        sqlite3_finalize(versionStmt)

        var tablesStmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(readerHandle, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;", -1, &tablesStmt, nil),
            SQLITE_OK
        )
        var tableNames: [String] = []
        while sqlite3_step(tablesStmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(tablesStmt, 0) {
                tableNames.append(String(cString: ptr))
            }
        }
        sqlite3_finalize(tablesStmt)
        XCTAssertEqual(tableNames, ["legacy_marker"])

        var rowStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(readerHandle, "SELECT note FROM legacy_marker WHERE id = 1;", -1, &rowStmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(rowStmt), SQLITE_ROW)
        let note = sqlite3_column_text(rowStmt, 0).map { String(cString: $0) }
        XCTAssertEqual(note, "preserve-me")
        sqlite3_finalize(rowStmt)
    }

    @MainActor
    func testReadOnlyRowsShowReconciliationBeforeHistoryInBothLanguages() async throws {
        _ = NSApplication.shared
        let operationID = UUID()
        let date = Date(timeIntervalSince1970: 1_765_000_000)
        let items = ["pending", "history", "no-outcome"].enumerated().map { index, name in
            OperationManifestItem(
                id: UUID(),
                identity: FileIdentity(volumeID: 1, fileID: UInt64(index + 1)),
                canonicalPath: "/Synthetic/ops/\(name).cache",
                fileType: .regularFile,
                logicalBytes: 4_096,
                modifiedAt: date,
                riskLevel: .r1,
                ruleID: "ops.bridge.r1"
            )
        }
        let pendingItem = items[0]
        let historyItem = items[1]
        let manifest = OperationManifest(
            id: operationID,
            createdAt: date,
            operationType: .cleanup,
            items: items,
            estimatedReclaimableBytes: nil
        )
        let outcomes = [
            OperationItemOutcome(itemID: pendingItem.id, status: .restored, trashPath: nil, error: nil),
            OperationItemOutcome(itemID: historyItem.id, status: .completed, trashPath: nil, error: nil)
        ]
        let pendingRecords = [
            pendingRecord(operationID: operationID, item: pendingItem, at: date),
            pendingRecord(operationID: UUID(), item: historyItem, at: date)
        ]
        let summaries = [OpsReadOnlyHistoryEntry(
            manifest: manifest,
            status: .completed,
            outcomes: outcomes,
            actualFreedBytes: nil,
            observedVolumeDeltaBytes: nil,
            pendingReconciliationRecords: pendingRecords
        )]
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(
            probe: StaticFDAProbe(outcome: .unknown),
            observableScope: .verifiedComplete,
            openURLHandler: { _ in }
        )

        for language in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(language)
            let snapshotRequested = XCTestExpectation(description: "离屏页已请求合成事务快照")
            let provider = InjectedOpsReadOnlyHistoryProvider(sourceLabel: "合成测试快照（非本机记录）") {
                snapshotRequested.fulfill()
                return summaries
            }
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 980, height: 900),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(
                rootView: OpsReadOnlyHostPage(
                    fdaChecker: fdaChecker,
                    localization: localization,
                    provider: provider
                )
                .environment(\.locale, localization.locale)
                // 离屏缓存没有窗口合成背景；固定高对比底色让 OCR 不受宿主外观影响。
                .environment(\.colorScheme, .light)
                .background(Color.white)
            )
            window.contentView = host
            // Vision 首次初始化可能耗时，先等真实页面请求快照，再做 OCR。
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let requestResult = await XCTWaiter.fulfillment(of: [snapshotRequested], timeout: 3)
            XCTAssertEqual(requestResult, .completed)

            let english = language == .en
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(20))
            var lines: [RenderedLine]
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                lines = try renderedLines(in: host, english: english)
                if items.allSatisfy({ item in lines.contains { $0.contains(item.canonicalPath) } }) {
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            } while clock.now < deadline

            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            let directPage = OpsReadOnlyHostPage(fdaChecker: fdaChecker, localization: localization, provider: nil)
            // 先用确定性投影核对完整精确文案与优先级（未决对账优先于历史 .restored，外事务记录不干扰）。
            XCTAssertEqual(
                directPage.itemDisplayStatus(isPending: true, recordedStatus: .restored),
                english ? "Pending reconciliation · Cannot undo or retry" : "待核对 · 当前不可撤销或重试"
            )
            XCTAssertEqual(
                directPage.itemDisplayStatus(isPending: false, recordedStatus: .completed),
                english ? "Ledger recorded: Moved to Trash" : "账本记载：已移入废纸篓"
            )
            XCTAssertEqual(
                directPage.itemDisplayStatus(isPending: false, recordedStatus: nil),
                english ? "No recorded result" : "无已记录结果"
            )

            let expectations: [(OperationManifestItem, String, [String])] = [
                (
                    pendingItem,
                    english ? "Pending reconciliation · Cannot undo or retry" : "待核对 · 当前不可撤销或重试",
                    // 中文 Vision OCR 偶将「撤」误识为形近字「撒」，保留同行语义锚点并已由上方精确断言兜底。
                    english ? ["Pending reconciliation", "Cannot undo or retry"] : ["待核对", "当前不可", "或重试"]
                ),
                (
                    historyItem,
                    english ? "Ledger recorded: Moved to Trash" : "账本记载：已移入废纸篓",
                    [english ? "Ledger recorded: Moved to Trash" : "账本记载：已移入废纸篓"]
                ),
                (
                    items[2],
                    english ? "No recorded result" : "无已记录结果",
                    [english ? "No recorded result" : "无已记录结果"]
                )
            ]
            for (item, expectedStatus, anchors) in expectations {
                let path = try XCTUnwrap(lines.first { $0.contains(item.canonicalPath) }, "缺少合成行 \(item.canonicalPath)，识别到：\(lines.map(\.text))")
                let status = try XCTUnwrap(
                    lines.first { line in anchors.allSatisfy { line.contains($0) } },
                    "条目未显示：\(expectedStatus)，识别到：\(lines.map(\.text))"
                )
                XCTAssertEqual(status.midY, path.midY, accuracy: 0.015, item.canonicalPath)
            }

            // 英文 OCR 可能把较小字号的 reconciliation 拼错。仍要求真实待对账行精确显示 1 条，
            // 并包含待对账标题首词与同一行的撤销/重试提示，不匹配一般事务记录文案。
            let showsOnePending = lines.contains { line in
                if !english { return line.contains("存在 1 条未决对账记录") }
                return line.alternatives.contains { alternative in
                    let text = RenderedLine.normalized(alternative)
                    return text.hasPrefix("pending") && text.contains("records1undoandretry")
                }
            }
            XCTAssertTrue(showsOnePending, "外事务记录不应计入本事务，识别到：\(lines.map(\.text))")
            let displayedText = Set(lines.map { RenderedLine.normalized($0.text) })
            let safeControls = english ? ["Reload"] : ["刷新核验"]
            let forbidden = english ? ["Undo", "Retry", "Delete", "Restored", "Ledger recorded: Restored"]
                : ["安全撤销", "重试", "删除", "已还原", "账本记载：已还原"]
            XCTAssertTrue(safeControls.allSatisfy { displayedText.contains(RenderedLine.normalized($0)) })
            XCTAssertFalse(forbidden.contains { displayedText.contains(RenderedLine.normalized($0)) })
        }
    }

    private func pendingRecord(operationID: UUID, item: OperationManifestItem, at date: Date) -> ReconciliationRecord {
        ReconciliationRecord(
            operationID: operationID,
            itemID: item.id,
            originalPath: item.canonicalPath,
            trashPath: nil,
            state: .unresolvedUndo,
            errorReason: nil,
            updatedAt: date
        )
    }

    private struct RenderedLine {
        let text: String
        let midY: CGFloat
        let alternatives: [String]

        static func normalized(_ text: String) -> String {
            let simplified = text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
            return simplified.lowercased().filter { $0.isLetter || $0.isNumber }
        }

        func contains(_ fragment: String) -> Bool {
            let expected = Self.normalized(fragment)
            return alternatives.contains { Self.normalized($0).contains(expected) }
        }
    }

    /// 只识别本测试合成窗口在内存中的画面，不请求系统无障碍或截屏权限，也不写图片文件。
    @MainActor
    private func renderedLines(in host: NSView, english: Bool) throws -> [RenderedLine] {
        let size = host.bounds.size
        guard size.width > 0, size.height > 0,
              let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(ceil(size.width * 3)),
                pixelsHigh: Int(ceil(size.height * 3)),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ) else { return [] }
        // 测试用固定 3× 位图，避免离屏视图依赖实际显示器缩放。
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = english ? ["en-US"] : ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { line in
            let alternatives = line.topCandidates(5).map(\.string)
            guard let text = alternatives.first else { return nil }
            return RenderedLine(text: text, midY: line.boundingBox.midY, alternatives: alternatives)
        }
    }

    @MainActor
    func testDefaultOperationsRouteDisclosesOfflineScopeInBothLanguagesWithCoverageGap() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        XCTAssertTrue(fdaChecker.hasCoverageGap)
        let page = OpsReadOnlyHostPage(fdaChecker: fdaChecker, localization: localization)
        let shellState = AppShellState(
            selectedDestination: .operations,
            localization: localization,
            fdaChecker: fdaChecker
        )

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            XCTAssertEqual(page.historySourceDisclosure, pref == .en
                ? "Read-only cold inspection: only copies flushed ledgers from this app's private directories into memory when requested, never creates directories/databases/lock files, and provides no delete or undo actions."
                : "纯只读冷读核验：仅在点击读取后从本应用私有目录复制已落盘账本到内存只读核验，绝不创建目录、数据库或锁文件，且不提供删除或撤销操作。")

            let host = NSHostingView(rootView: MainWindowView(shellState: shellState))
            host.frame = NSRect(x: 0, y: 0, width: 1_040, height: 680)
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(host.window)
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

            let page = OpsReadOnlyHostPage(fdaChecker: fdaChecker, localization: localization, provider: provider)
            XCTAssertEqual(page.historySourceDisclosure, pref == .en
                ? "Showing verified read-only operation records from the supplied source."
                : "正在展示由显式只读数据源提供的核验事务记录。")
            let view = NSHostingView(rootView: page.environment(\.locale, localization.locale))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
        }
    }

    @MainActor
    func testOperationTypeLabelsUninstallNoticeAndBilingualMetricsProjection() {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let sampleID = UUID(uuidString: "00000000-0000-0000-0000-000000000388") ?? UUID()
        let item = OperationManifestItem(
            id: UUID(),
            identity: FileIdentity(volumeID: 1, fileID: 388),
            canonicalPath: "/Synthetic/ops/sample.app",
            fileType: .directory,
            logicalBytes: 2_048,
            modifiedAt: fixedDate,
            riskLevel: .r2,
            ruleID: "ops.type.projection"
        )
        func entry(
            type: OperationType = .cleanup,
            estimated: Int64? = nil,
            observedDelta: Int64? = nil,
            actualFreed: Int64? = nil
        ) -> OpsReadOnlyHistoryEntry {
            OpsReadOnlyHistoryEntry(
                manifest: OperationManifest(
                    id: sampleID,
                    createdAt: fixedDate,
                    operationType: type,
                    items: [item],
                    estimatedReclaimableBytes: estimated
                ),
                status: .completed,
                outcomes: [],
                actualFreedBytes: actualFreed,
                observedVolumeDeltaBytes: observedDelta
            )
        }

        let expectedLabels: [(OperationType, String, String)] = [
            (.trash, "移入废纸篓", "Move to Trash"),
            (.uninstall, "应用卸载", "App Uninstall"),
            (.dedupeTrash, "重复文件清理", "Duplicate Cleanup"),
            (.cleanup, "规则清理", "Rule Cleanup")
        ]

        for (pref, english) in [(AppLanguagePreference.zhHans, false), (.en, true)] {
            localization.setPreference(pref)
            let page = OpsReadOnlyHostPage(fdaChecker: fdaChecker, localization: localization, provider: nil)
            XCTAssertEqual(
                page.operationTitle(for: sampleID),
                english ? "Operation \(sampleID.uuidString)" : "事务 \(sampleID.uuidString)"
            )
            for (type, zhLabel, enLabel) in expectedLabels {
                XCTAssertEqual(page.operationTypeLabel(for: type), english ? enLabel : zhLabel)
                let notice = page.uninstallNoInAppUndoNotice(for: type)
                if type == .uninstall {
                    XCTAssertEqual(
                        notice,
                        english
                            ? "App uninstall records are history only and do not support in-app undo."
                            : "应用卸载仅保留历史记录，不提供应用内撤销。"
                    )
                } else {
                    XCTAssertNil(notice)
                }
            }

            let unknownText = english ? "Unknown" : "未知"
            let missingMetrics = page.operationMetricsTexts(for: entry(estimated: nil, observedDelta: nil, actualFreed: nil))
            XCTAssertEqual(missingMetrics.estimated, english ? "Estimated reclaimable: \(unknownText)" : "估算可回收：\(unknownText)")
            XCTAssertEqual(missingMetrics.observedDelta, english ? "Observed volume change: \(unknownText)" : "实测卷容量变化：\(unknownText)")
            XCTAssertEqual(missingMetrics.actualFreed, english ? "Ledger recorded freed: \(unknownText)" : "账本记录释放：\(unknownText)")

            let zeroMetrics = page.operationMetricsTexts(for: entry(estimated: 0, observedDelta: 0, actualFreed: 0))
            XCTAssertEqual(zeroMetrics.estimated, english ? "Estimated reclaimable: 0 B" : "估算可回收：0 B")
            XCTAssertEqual(zeroMetrics.observedDelta, english ? "Observed volume change: 0 B" : "实测卷容量变化：0 B")
            XCTAssertEqual(zeroMetrics.actualFreed, english ? "Ledger recorded freed: 0 B" : "账本记录释放：0 B")

            let invalidMetrics = page.operationMetricsTexts(for: entry(estimated: -1, observedDelta: Int64.min, actualFreed: -42))
            XCTAssertEqual(invalidMetrics.estimated, english ? "Estimated reclaimable: \(unknownText)" : "估算可回收：\(unknownText)")
            XCTAssertEqual(invalidMetrics.observedDelta, english ? "Observed volume change: \(unknownText)" : "实测卷容量变化：\(unknownText)")
            XCTAssertEqual(invalidMetrics.actualFreed, english ? "Ledger recorded freed: \(unknownText)" : "账本记录释放：\(unknownText)")

            let signedMetrics = page.operationMetricsTexts(for: entry(estimated: 4_096, observedDelta: -1_024, actualFreed: 2_048))
            XCTAssertTrue(signedMetrics.observedDelta.contains("-"))
            XCTAssertFalse(signedMetrics.estimated.contains(unknownText))
            XCTAssertFalse(signedMetrics.actualFreed.contains(unknownText))
        }
    }

    @MainActor
    func testUninstallAndCleanupHistoryMountOffscreenWithBilingualNoticeAndNoUndoAction() async throws {
        _ = NSApplication.shared
        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let uninstallItem = OperationManifestItem(
            id: UUID(),
            identity: FileIdentity(volumeID: 1, fileID: 901),
            canonicalPath: "/Synthetic/Applications/Sample.app",
            fileType: .directory,
            logicalBytes: 8_192,
            modifiedAt: fixedDate,
            riskLevel: .r2,
            ruleID: "ops.uninstall.synthetic"
        )
        let cleanupItem = OperationManifestItem(
            id: UUID(),
            identity: FileIdentity(volumeID: 1, fileID: 902),
            canonicalPath: "/Synthetic/Caches/sample.cache",
            fileType: .regularFile,
            logicalBytes: 4_096,
            modifiedAt: fixedDate,
            riskLevel: .r1,
            ruleID: "ops.cleanup.synthetic"
        )
        let uninstallEntry = OpsReadOnlyHistoryEntry(
            manifest: OperationManifest(
                id: UUID(),
                createdAt: fixedDate,
                operationType: .uninstall,
                items: [uninstallItem],
                estimatedReclaimableBytes: 0
            ),
            status: .completed,
            outcomes: [OperationItemOutcome(
                itemID: uninstallItem.id,
                status: .completed,
                trashPath: "/Synthetic/.Trash/Sample.app",
                error: nil
            )],
            actualFreedBytes: nil,
            observedVolumeDeltaBytes: nil
        )
        let cleanupEntry = OpsReadOnlyHistoryEntry(
            manifest: OperationManifest(
                id: UUID(),
                createdAt: fixedDate,
                operationType: .cleanup,
                items: [cleanupItem],
                estimatedReclaimableBytes: 4_096
            ),
            status: .completed,
            outcomes: [OperationItemOutcome(
                itemID: cleanupItem.id,
                status: .completed,
                trashPath: "/Synthetic/.Trash/sample.cache",
                error: nil
            )],
            actualFreedBytes: 4_096,
            observedVolumeDeltaBytes: 4_096
        )

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let english = pref == .en
            let requested = XCTestExpectation(description: "离屏只读宿主页已加载合成卸载与清理记录")
            let provider = InjectedOpsReadOnlyHistoryProvider(sourceLabel: "合成卸载与清理历史（非真实磁盘）") {
                requested.fulfill()
                return [uninstallEntry, cleanupEntry]
            }
            let viewModel = OpsReadOnlyHostViewModel(provider: provider)
            let page = OpsReadOnlyHostPage(localization: localization, viewModel: viewModel)
            XCTAssertNotNil(page.uninstallNoInAppUndoNotice(for: .uninstall))
            XCTAssertNil(page.uninstallNoInAppUndoNotice(for: .cleanup))

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 720),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }

            let host = NSHostingView(rootView: page.environment(\.locale, localization.locale))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            await viewModel.reload()
            let waitResult = await XCTWaiter.fulfillment(of: [requested], timeout: 3)
            XCTAssertEqual(waitResult, .completed)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            guard case let .verified(entries) = viewModel.state else {
                return XCTFail("预期加载合成历史成功，实际状态：\(viewModel.state)")
            }
            XCTAssertEqual(entries, [uninstallEntry, cleanupEntry])
            XCTAssertEqual(
                page.operationTypeLabel(for: .uninstall),
                english ? "App Uninstall" : "应用卸载"
            )
            XCTAssertEqual(
                page.operationTypeLabel(for: .cleanup),
                english ? "Rule Cleanup" : "规则清理"
            )
            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
        }
    }

    @MainActor
    func testLocalOperationsLedgerProviderReadsRealTempUninstallAndXcodeCacheLedgersWithoutModifyingFiles() async throws {
        let support = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("sg-ops-bridge-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: support) }

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let uninstallOpID = UUID()
        let uninstallItemID = UUID()
        let cacheOpID = UUID()
        let cacheItemID = UUID()

        for (scope, opID, itemID, opType, path) in [
            (LocalOperationLedgerScope.uninstall, uninstallOpID, uninstallItemID, OperationType.uninstall, "/private/tmp/Demo.app"),
            (LocalOperationLedgerScope.xcodeCache, cacheOpID, cacheItemID, OperationType.cleanup, "/private/tmp/DerivedData/ModuleCache.noindex")
        ] {
            let dir = support.appendingPathComponent(scope.directoryName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let dbURL = dir.appendingPathComponent(LocalOperationLedgerScope.databaseFileName)
            let ledger = try FeatureLedger(databaseURL: dbURL)
            let manifest = OperationManifest(
                id: opID,
                createdAt: fixedDate,
                operationType: opType,
                items: [
                    OperationManifestItem(
                        id: itemID,
                        identity: FileIdentity(volumeID: 1, fileID: 777),
                        canonicalPath: path,
                        fileType: .directory,
                        logicalBytes: 8_192,
                        modifiedAt: fixedDate,
                        riskLevel: .r2,
                        ruleID: opType == .uninstall ? "uninstall.app" : "xcode.cache"
                    )
                ],
                estimatedReclaimableBytes: 8_192
            )
            try await ledger.storeOperationManifest(manifest)
            try await ledger.recordOperationProgress(
                id: opID,
                outcomes: [OperationItemOutcome(itemID: itemID, status: .completed, trashPath: "/private/tmp/.Trash/moved", error: nil)],
                finalStatus: .completed,
                measuredFreedBytes: 8_192
            )
            try await ledger.close()

            let contentsBefore = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
            let provider = LocalOperationsLedgerProvider(scope: scope, applicationSupportURL: support)
            let vm = OpsReadOnlyHostViewModel(provider: provider)
            await vm.reload()

            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), contentsBefore)
            XCTAssertFalse(vm.isLocalLedgerNotCreated)
            guard case let .verified(entries) = vm.state, entries.count == 1 else {
                return XCTFail("预期加载 \(scope.directoryName) 1 条记录，实际：\(vm.state)")
            }
            XCTAssertEqual(entries[0].id, opID)
            XCTAssertEqual(entries[0].manifest.operationType, opType)
            XCTAssertNil(entries[0].observedVolumeDeltaBytes)
        }
    }

    @MainActor
    func testLocalOperationsLedgerProviderFailsClosedOnCorruptedOrUnmatchedReconciliationWithoutLeakingSecrets() async throws {
        let support = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("sg-ops-bridge-recon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: support) }

        let dir = support.appendingPathComponent(LocalOperationLedgerScope.uninstall.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let dbURL = dir.appendingPathComponent(LocalOperationLedgerScope.databaseFileName)
        let reconURL = dir.appendingPathComponent(LocalOperationLedgerScope.reconciliationFileName)

        let opID = UUID()
        let itemID = UUID()
        let foreignOpID = UUID()
        let secretPath = "/private/tmp/SecretUserApp.app"
        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)

        let ledger = try FeatureLedger(databaseURL: dbURL)
        try await ledger.storeOperationManifest(
            OperationManifest(
                id: opID,
                createdAt: fixedDate,
                operationType: .uninstall,
                items: [
                    OperationManifestItem(
                        id: itemID,
                        identity: FileIdentity(volumeID: 1, fileID: 888),
                        canonicalPath: secretPath,
                        fileType: .directory,
                        logicalBytes: 4_096,
                        modifiedAt: fixedDate,
                        riskLevel: .r2,
                        ruleID: "uninstall.app"
                    )
                ],
                estimatedReclaimableBytes: 4_096
            )
        )
        try await ledger.close()

        let provider = LocalOperationsLedgerProvider(scope: .uninstall, applicationSupportURL: support)

        // 1. 损坏的 .reconciliation.json -> .localLedgerUnavailable 且不泄露路径
        try Data("{broken-json".utf8).write(to: reconURL)
        let brokenVM = OpsReadOnlyHostViewModel(provider: provider)
        await brokenVM.reload()
        guard case let .failed(brokenReason) = brokenVM.state else {
            return XCTFail("损坏对账 JSON 必须 fail-closed")
        }
        XCTAssertEqual(brokenVM.evidenceMismatch, .localLedgerUnavailable)
        XCTAssertFalse(brokenReason.contains(support.path))

        // 2. 合法 JSON 但属于窗口外事务 -> .unmatchedPendingReconciliation 且不泄露路径或 ID
        let foreignRecord = ReconciliationRecord(
            operationID: foreignOpID,
            itemID: UUID(),
            originalPath: secretPath,
            trashPath: nil,
            state: .unresolvedDestination,
            errorReason: nil,
            updatedAt: fixedDate
        )
        try JSONEncoder().encode([foreignRecord]).write(to: reconURL)
        let unmatchedVM = OpsReadOnlyHostViewModel(provider: provider)
        await unmatchedVM.reload()
        guard case let .failed(unmatchedReason) = unmatchedVM.state else {
            return XCTFail("未匹配对账记录必须 fail-closed")
        }
        XCTAssertEqual(unmatchedVM.evidenceMismatch, .unmatchedPendingReconciliation)
        XCTAssertFalse(unmatchedReason.contains(secretPath))
        XCTAssertFalse(unmatchedReason.contains(foreignOpID.uuidString))

        // 3. 匹配当前事务的未决对账记录 -> 成功挂入 pendingReconciliationRecords
        let matchedRecord = ReconciliationRecord(
            operationID: opID,
            itemID: itemID,
            originalPath: secretPath,
            trashPath: nil,
            state: .unresolvedUndo,
            errorReason: nil,
            updatedAt: fixedDate
        )
        try JSONEncoder().encode([matchedRecord]).write(to: reconURL)
        let matchedVM = OpsReadOnlyHostViewModel(provider: provider)
        await matchedVM.reload()
        guard case let .verified(entries) = matchedVM.state, entries.count == 1 else {
            return XCTFail("匹配对账记录应成功进入 .verified，实际：\(matchedVM.state)")
        }
        XCTAssertEqual(entries[0].pendingReconciliationRecords, [matchedRecord])
    }

    @MainActor
    func testOpsReadOnlyHostPageLocalModeRendersSelectorAndLoadedRecordsInBothLanguagesWithoutUndoActions() async throws {
        _ = NSApplication.shared
        let support = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("sg-ops-bridge-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: support) }

        let dir = support.appendingPathComponent(LocalOperationLedgerScope.uninstall.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let dbURL = dir.appendingPathComponent(LocalOperationLedgerScope.databaseFileName)
        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let opID = UUID()
        let itemID = UUID()

        let ledger = try FeatureLedger(databaseURL: dbURL)
        try await ledger.storeOperationManifest(
            OperationManifest(
                id: opID,
                createdAt: fixedDate,
                operationType: .uninstall,
                items: [
                    OperationManifestItem(
                        id: itemID,
                        identity: FileIdentity(volumeID: 1, fileID: 999),
                        canonicalPath: "/private/tmp/SampleLocal.app",
                        fileType: .directory,
                        logicalBytes: 4_096,
                        modifiedAt: fixedDate,
                        riskLevel: .r2,
                        ruleID: "uninstall.app"
                    )
                ],
                estimatedReclaimableBytes: 4_096
            )
        )
        try await ledger.recordOperationProgress(
            id: opID,
            outcomes: [OperationItemOutcome(itemID: itemID, status: .completed, trashPath: "/private/tmp/.Trash/SampleLocal.app", error: nil)],
            finalStatus: .completed,
            measuredFreedBytes: 4_096
        )
        try await ledger.close()

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let english = pref == .en
            let vm = OpsReadOnlyHostViewModel()
            let page = OpsReadOnlyHostPage(
                localization: localization,
                viewModel: vm,
                localApplicationSupportURL: support
            )

            let host = NSHostingView(rootView: page.environment(\.locale, localization.locale))
            host.frame = NSRect(x: 0, y: 0, width: 960, height: 760)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(vm.state, .unselected, "默认进入局部冷读模式绝不静默读盘")

            let initialLines = try renderedLines(in: host, english: english)
            let readButtonText = english ? "Read Local Ledger" : "读取本机账本"
            XCTAssertTrue(initialLines.contains { $0.contains(readButtonText) }, "缺少读取按钮文案：\(initialLines.map(\.text))")

            await vm.load(provider: LocalOperationsLedgerProvider(scope: .uninstall, applicationSupportURL: support))
            host.layoutSubtreeIfNeeded()
            let loadedLines = try renderedLines(in: host, english: english)
            XCTAssertTrue(loadedLines.contains { $0.contains("/private/tmp/SampleLocal.app") }, "应渲染真实本机事务条目")
            XCTAssertTrue(
                loadedLines.contains { $0.contains(english ? "App uninstall records are history only" : "应用卸载仅保留历史记录") },
                "应渲染应用卸载不提供应用内撤销提示"
            )
            let forbidden = english ? ["Undo", "Retry", "Delete"] : ["安全撤销", "重试", "删除"]
            let renderedNormalized = Set(loadedLines.map { RenderedLine.normalized($0.text) })
            XCTAssertFalse(forbidden.contains { renderedNormalized.contains(RenderedLine.normalized($0)) })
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
