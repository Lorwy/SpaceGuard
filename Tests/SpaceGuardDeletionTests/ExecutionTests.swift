import Darwin
import Foundation
import XCTest
@testable import SpaceGuardCore
@testable import SpaceGuardDeletion
@testable import SpaceGuardStorage

/// 非提权废纸篓执行、未决对账暂停、观测分离与冲突安全撤销单元测试（纯内存/注入无磁盘副作用替身）。
final class ExecutionTests: XCTestCase {
    private var tempRootURL: URL?
    private static let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private static let testHome = "/Users/alice"

    override func setUpWithError() throws {
        try super.setUpWithError()
        let rawTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardExecTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawTemp, withIntermediateDirectories: true)
        tempRootURL = rawTemp
    }

    override func tearDownWithError() throws {
        if let root = tempRootURL {
            if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    _ = chmod(url.path, 0o755)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        tempRootURL = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. 阶段稿默认停用真实文件操作 & Posix 探针禁止解析回退

    func testDefaultAdaptersAreDisabledForExecutionAndUndo() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/disabled-test.bin"
        env.fs.putFile(path: filePath, fileID: 101, size: 1024, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [1024])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        // 不注入 trashAdapter：必须使用 DisabledTrashAdapter 拒绝真实操作并进入未决暂停
        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        do {
            _ = try await executor.execute(manifest: manifest, authorization: auth)
            XCTFail("默认停用废纸篓适配器应拒绝执行")
        } catch let error as SpaceGuardError {
            guard case .storageError = error else {
                XCTFail("期望 storageError，实际为: \(error)")
                return
            }
        }
        try await executor.close()

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let execPending = try journal.records(forOperationID: manifest.id)
        XCTAssertEqual(execPending.first?.state, .unresolvedExecution)
        XCTAssertTrue(env.fs.exists(at: filePath))

        // 构造一条已完成的模拟记录，测试不注入 restoreAdapter 时 UndoExecutorActor 默认停用还原
        let op2Manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [1024])
        let auth2 = try await issueR1Authorization(authority: authority, manifest: op2Manifest)
        let enabledExecutor = try makeExecutor(env: env, authority: authority)
        _ = try await enabledExecutor.execute(manifest: op2Manifest, authorization: auth2)
        try await enabledExecutor.close()

        let defaultUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            denylist: env.denylist
        )
        do {
            _ = try await defaultUndo.restore(operationID: op2Manifest.id, itemID: op2Manifest.items[0].id)
            XCTFail("默认停用还原适配器应拒绝执行")
        } catch let error as SpaceGuardError {
            guard case .storageError = error else {
                XCTFail("期望 storageError，实际为: \(error)")
                return
            }
        }
        let undoPending = try journal.records(forOperationID: op2Manifest.id)
        XCTAssertEqual(undoPending.first?.state, .unresolvedUndo)
        try await defaultUndo.close()
    }

    func testPosixProbeDoesNotFallbackToCanonicalPathWhenRealpathFails() throws {
        guard let root = tempRootURL else {
            XCTFail("临时目录未初始化")
            return
        }
        let danglingPath = root.appendingPathComponent("dangling-link").path
        let missingTarget = root.appendingPathComponent("missing-target").path
        try FileManager.default.createSymbolicLink(atPath: danglingPath, withDestinationPath: missingTarget)

        let item = OperationManifestItem(
            identity: FileIdentity(volumeID: 1, fileID: 99),
            canonicalPath: danglingPath,
            fileType: .symbolicLink,
            logicalBytes: Int64(missingTarget.utf8.count),
            modifiedAt: Self.baseDate,
            riskLevel: .r1
        )
        let probe = PosixReadOnlyTargetProbe()
        let observation = try probe.probe(item: item)
        XCTAssertNotNil(observation)
        // realpath 对悬空软链失败，必须严格返回 nil，绝不回退为原路径
        XCTAssertNil(observation?.targetSnapshot.resolvedPath)
    }

    // MARK: - 2. 内存安全执行、逐项记账与卷容量仅作观测

    func testExecuteInMemoryAndVolumeDeltaIsObservationOnly() async throws {
        let env = try makeTestEnvironment()
        let fileA = "/Users/alice/Library/Caches/com.example/a.bin"
        let fileB = "/Users/alice/Library/Caches/com.example/b.bin"
        env.fs.putFile(path: fileA, fileID: 201, size: 2048, modifiedAt: Self.baseDate)
        env.fs.putFile(path: fileB, fileID: 202, size: 4096, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [fileA, fileB], estimatedBytes: [2048, 4096])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let measurer = SequenceCapacityMeasurer(readings: [10_000, 14_096])
        let executor = try makeExecutor(env: env, authority: authority, capacityMeasurer: measurer)
        let result = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        XCTAssertEqual(result.operation.status, .completed)
        XCTAssertEqual(result.operation.manifest.estimatedReclaimableBytes, 6144)
        // 卷空闲容量差值仅作观测参考，账本 actualFreedBytes 严格保持 nil
        XCTAssertEqual(result.observedVolumeDeltaBytes, 4096)
        XCTAssertNil(result.operation.actualFreedBytes)
        XCTAssertTrue(result.pendingReconciliationRecords.isEmpty)
        XCTAssertFalse(env.fs.exists(at: fileA))
        XCTAssertFalse(env.fs.exists(at: fileB))
    }

    // MARK: - 3. TOCTOU 漂移 / 零身份 / Denylist 不影响兄弟条目

    func testPartialTOCTOUDriftAndZeroIdentitySkippedWithoutBlockingSiblings() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/ok-1.log"
        let file2 = "/Users/alice/Library/Caches/com.example/drift-2.log"
        let file3 = "/Users/alice/Library/Caches/com.example/unresolved-3.log"
        let file4 = "/Users/alice/Library/Caches/com.example/ok-4.log"
        for (idx, path) in [file1, file2, file3, file4].enumerated() {
            env.fs.putFile(path: path, fileID: UInt64(300 + idx), size: 512, modifiedAt: Self.baseDate)
        }

        let manifest = try buildManifest(
            from: env.fs,
            paths: [file1, file2, file3, file4],
            estimatedBytes: [512, 512, 512, 512]
        )
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        // 模拟授权后 file2 大小漂移，file3 解析失败（resolvedPath = nil）
        env.fs.putFile(path: file2, fileID: 301, size: 999, modifiedAt: Self.baseDate)
        env.fs.setResolvedPathOverride(path: file3, resolvedPath: nil)

        let executor = try makeExecutor(env: env, authority: authority)
        let result = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        XCTAssertEqual(result.operation.status, .partiallyCompleted)
        XCTAssertEqual(result.operation.outcomes.map(\.status), [.completed, .toctouMismatch, .toctouMismatch, .completed])
        XCTAssertFalse(env.fs.exists(at: file1))
        XCTAssertTrue(env.fs.exists(at: file2))
        XCTAssertTrue(env.fs.exists(at: file3))
        XCTAssertFalse(env.fs.exists(at: file4))
    }

    // MARK: - 4. 中途取消与授权撤销

    func testMidRunCancellationAndRevokedAuthorization() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/c1.bin"
        let file2 = "/Users/alice/Library/Caches/com.example/c2.bin"
        env.fs.putFile(path: file1, fileID: 401, size: 128, modifiedAt: Self.baseDate)
        env.fs.putFile(path: file2, fileID: 402, size: 128, modifiedAt: Self.baseDate)

        let manifest1 = try buildManifest(from: env.fs, paths: [file1, file2], estimatedBytes: [128, 128])
        let authority = AuthorizationAuthority()
        let auth1 = try await issueR1Authorization(authority: authority, manifest: manifest1)

        let flag = CancellationFlag()
        let trashWithCancel = InMemoryTrashAdapter(fs: env.fs, onTrashed: { _ in flag.cancel() })
        let executor1 = try makeExecutor(env: env, authority: authority, trashAdapter: trashWithCancel)
        let res1 = try await executor1.execute(
            manifest: manifest1,
            authorization: auth1,
            cancellationCheck: { flag.isCancelled }
        )
        try await executor1.close()

        XCTAssertEqual(res1.operation.status, .partiallyCompleted)
        XCTAssertEqual(res1.operation.outcomes.map(\.status), [.completed, .skipped])
        XCTAssertTrue(env.fs.exists(at: file2))

        // 提前撤销授权
        let manifest2 = try buildManifest(from: env.fs, paths: [file2], estimatedBytes: [128])
        let auth2 = try await issueR1Authorization(authority: authority, manifest: manifest2)
        await authority.revoke(authorizationID: auth2.id, at: Self.baseDate, reason: "取消")

        let executor2 = try makeExecutor(env: env, authority: authority)
        let res2 = try await executor2.execute(manifest: manifest2, authorization: auth2)
        try await executor2.close()

        XCTAssertEqual(res2.operation.status, .cancelled)
        XCTAssertNil(res2.operation.actualFreedBytes)
        XCTAssertEqual(res2.operation.outcomes.first?.status, .skipped)
    }

    // MARK: - 5. 移动与记账之间的未决对账状态（暂停并阻止重试）

    func testEmptyDestinationEntersPendingReconciliationAndBlocksRetry() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/unresolved.bin"
        env.fs.putFile(path: file1, fileID: 501, size: 256, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [file1], estimatedBytes: [256])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let emptyTrash = StubTrashAdapter { _ in "" }
        let executor = try makeExecutor(env: env, authority: authority, trashAdapter: emptyTrash)

        do {
            _ = try await executor.execute(manifest: manifest, authorization: auth)
            XCTFail("未返回去向路径应进入未决对账暂停状态并抛出错误")
        } catch let error as SpaceGuardError {
            guard case .storageError = error else {
                XCTFail("期望 storageError，实际为: \(error)")
                return
            }
        }

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let pendingRecords = try journal.records(forOperationID: manifest.id)
        XCTAssertEqual(pendingRecords.count, 1)
        XCTAssertEqual(pendingRecords.first?.state, .unresolvedDestination)

        // 后续同清单重试必须暂停拒绝直接重做
        do {
            _ = try await executor.execute(manifest: manifest, authorization: auth)
            XCTFail("存在未决对账记录时禁止直接重试")
        } catch let error as SpaceGuardError {
            guard case .storageError = error else {
                XCTFail("期望 storageError，实际为: \(error)")
                return
            }
        }
        try await executor.close()
    }

    func testMovedPendingLedgerEntersPendingReconciliationAndBlocksRetry() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/ledger-fail.bin"
        env.fs.putFile(path: file1, fileID: 502, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [file1], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            beforeLedgerCommitHook: { outcome in
                if outcome.status == .completed {
                    throw SpaceGuardError.storageError(reason: "模拟账本落盘 I/O 失败")
                }
            }
        )

        do {
            _ = try await executor.execute(manifest: manifest, authorization: auth)
            XCTFail("移动成功但记账失败应进入未决对账状态")
        } catch let error as SpaceGuardError {
            guard case .storageError = error else {
                XCTFail("期望 storageError，实际为: \(error)")
                return
            }
        }

        let records = try journal.records(forOperationID: manifest.id)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.state, .movedPendingLedger)
        XCTAssertNotNil(records.first?.trashPath)

        // 未决对账记录存在时，拒绝重试执行且拒绝撤销
        let undoActor = try makeUndoExecutor(env: env)
        do {
            _ = try await undoActor.restore(operationID: manifest.id, itemID: manifest.items[0].id)
            XCTFail("存在未决对账记录时禁止执行撤销")
        } catch let error as SpaceGuardError {
            guard case .storageError = error else {
                XCTFail("期望 storageError，实际为: \(error)")
                return
            }
        }

        try await undoActor.close()
        try await executor.close()
    }

    func testMoveToTrashExceptionRetainsPendingReconciliationAndBlocksRetry() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/throw-on-move.bin"
        env.fs.putFile(path: filePath, fileID: 503, size: 256, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [256])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let throwingTrash = StubTrashAdapter { _ in
            throw SpaceGuardError.systemCallFailed(operation: "trashItem", path: filePath, errnoCode: EIO)
        }
        let executor = try makeExecutor(env: env, authority: authority, trashAdapter: throwingTrash)
        await assertThrowsStorageError {
            _ = try await executor.execute(manifest: manifest, authorization: auth)
        }

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let pending = try journal.records(forOperationID: manifest.id)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.state, .unresolvedExecution)

        // 保留未决状态下绝不允许直接重试
        await assertThrowsStorageError {
            _ = try await executor.execute(manifest: manifest, authorization: auth)
        }
        try await executor.close()
    }

    func testUndoExceptionAndLedgerFailureRetainPendingReconciliationAndBlockRetry() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/undo-err-1.bin"
        let file2 = "/Users/alice/Library/Caches/com.example/undo-err-2.bin"
        env.fs.putFile(path: file1, fileID: 504, size: 256, modifiedAt: Self.baseDate)
        env.fs.putFile(path: file2, fileID: 505, size: 256, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [file1, file2], estimatedBytes: [256, 256])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        _ = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))

        // 1. 还原适配器抛出异常 -> 保留 unresolvedUndo 并阻断重做
        let throwingUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: StubUndoRestoreAdapter { _, _ in
                throw SpaceGuardError.systemCallFailed(operation: "restore", path: file1, errnoCode: EIO)
            },
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        await assertThrowsStorageError {
            _ = try await throwingUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        XCTAssertEqual(try journal.records(forOperationID: manifest.id).first?.state, .unresolvedUndo)
        await assertThrowsStorageError {
            _ = try await throwingUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        try await throwingUndo.close()

        // 清理操作1的未决后，测试 2. 还原成功但账本落盘失败 -> restoredPendingLedger
        try journal.settle(operationID: manifest.id, itemID: manifest.items[0].id)
        let hookUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: env.undoAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            beforeLedgerCommitHook: {
                throw SpaceGuardError.storageError(reason: "模拟还原记账失败")
            }
        )
        await assertThrowsStorageError {
            _ = try await hookUndo.restore(operationID: manifest.id, itemID: manifest.items[1].id)
        }
        XCTAssertEqual(try journal.records(forOperationID: manifest.id).first?.state, .restoredPendingLedger)
        await assertThrowsStorageError {
            _ = try await hookUndo.restore(operationID: manifest.id, itemID: manifest.items[1].id)
        }
        try await hookUndo.close()
    }

    func testCorruptedOrInaccessibleReconciliationJournalFailsClosedInsteadOfReturningEmpty() throws {
        guard let root = tempRootURL else {
            XCTFail("临时目录未初始化")
            return
        }
        let corruptURL = root.appendingPathComponent("corrupt.reconciliation.json")
        try Data("{not-valid-json".utf8).write(to: corruptURL)
        let corruptJournal = ReconciliationJournal(journalURL: corruptURL)

        XCTAssertThrowsError(try corruptJournal.records(forOperationID: UUID())) { error in
            guard case SpaceGuardError.storageError = error else {
                XCTFail("损坏对账日志必须报错停止，实际为: \(error)")
                return
            }
        }

        let unreadableURL = root.appendingPathComponent("unreadable.reconciliation.json")
        try Data("[]".utf8).write(to: unreadableURL)
        XCTAssertEqual(chmod(unreadableURL.path, 0o000), 0)
        defer { _ = chmod(unreadableURL.path, 0o600) }
        let unreadableJournal = ReconciliationJournal(journalURL: unreadableURL)

        XCTAssertThrowsError(try unreadableJournal.records(forOperationID: UUID())) { error in
            guard case SpaceGuardError.storageError = error else {
                XCTFail("不可读对账日志必须报错停止，绝不能返回空数组，实际为: \(error)")
                return
            }
        }
    }

    // MARK: - 6. 断点恢复与幂等重试

    func testResumePendingOperationIdempotentRetryAndTamperRejection() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/r1.bin"
        let file2 = "/Users/alice/Library/Caches/com.example/r2.bin"
        env.fs.putFile(path: file1, fileID: 601, size: 512, modifiedAt: Self.baseDate)
        env.fs.putFile(path: file2, fileID: 602, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [file1, file2], estimatedBytes: [512, 512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let interrupted = try await executor.execute(manifest: manifest, authorization: auth, stepLimit: 1)
        XCTAssertEqual(interrupted.operation.status, .pending)
        XCTAssertEqual(interrupted.operation.outcomes.map(\.status), [.completed, .pending])
        XCTAssertEqual(env.trashAdapter.movedPaths, [file1])

        let resumed = try await executor.execute(manifest: manifest, authorization: auth)
        XCTAssertEqual(resumed.operation.status, .completed)
        XCTAssertEqual(env.trashAdapter.movedPaths, [file1, file2])

        let replayed = try await executor.execute(manifest: manifest, authorization: auth)
        XCTAssertEqual(replayed.operation, resumed.operation)
        XCTAssertEqual(env.trashAdapter.movedPaths, [file1, file2])

        // 同 ID 篡改内容必须拒绝
        let tamperedItem = OperationManifestItem(
            id: manifest.items[0].id,
            identity: manifest.items[0].identity,
            canonicalPath: file1,
            fileType: .regularFile,
            logicalBytes: 999_999,
            modifiedAt: manifest.items[0].modifiedAt,
            riskLevel: .r1
        )
        let tampered = OperationManifest(
            id: manifest.id,
            createdAt: manifest.createdAt,
            operationType: .cleanup,
            items: [tamperedItem],
            estimatedReclaimableBytes: 999_999
        )
        do {
            _ = try await executor.execute(manifest: tampered, authorization: auth)
            XCTFail("同 ID 篡改清单应被拒绝")
        } catch let error as SpaceGuardError {
            guard case .toctouMismatch = error else {
                XCTFail("期望 toctouMismatch，实际为: \(error)")
                return
            }
        }
        try await executor.close()
    }

    // MARK: - 7. 撤销身份核对与目的地安全冲突校验

    func testUndoChecksTrashIdentityAndBlocksReplacedTrashObject() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/undo-id.bin"
        env.fs.putFile(path: file1, fileID: 701, size: 1024, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [file1], estimatedBytes: [1024])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let executed = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        let trashPath = try XCTUnwrap(executed.operation.outcomes.first?.trashPath)
        // 篡改废纸篓中对象的底层身份（模拟废纸篓对象被替换）
        env.fs.putFile(path: trashPath, fileID: 9999, size: 1024, modifiedAt: Self.baseDate)

        let undoActor = try makeUndoExecutor(env: env)
        do {
            _ = try await undoActor.restore(operationID: manifest.id, itemID: manifest.items[0].id)
            XCTFail("废纸篓对象身份变更应被撤销器拦截")
        } catch let error as SpaceGuardError {
            guard case .toctouMismatch = error else {
                XCTFail("期望 toctouMismatch，实际为: \(error)")
                return
            }
        }
        try await undoActor.close()
    }

    func testUndoSuccessAndDestinationConflictChecks() async throws {
        let env = try makeTestEnvironment()
        let file1 = "/Users/alice/Library/Caches/com.example/undo-ok.bin"
        let file2 = "/Users/alice/Library/Caches/com.example/undo-conflict.bin"
        env.fs.putFile(path: file1, fileID: 801, size: 512, modifiedAt: Self.baseDate)
        env.fs.putFile(path: file2, fileID: 802, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [file1, file2], estimatedBytes: [512, 512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let executed = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        let undoActor = try makeUndoExecutor(env: env)
        // 1. file1 正常还原成功并保留 trashPath 审计
        let restored = try await undoActor.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        XCTAssertEqual(restored.status, .restored)
        XCTAssertEqual(restored.trashPath, executed.operation.outcomes[0].trashPath)
        XCTAssertTrue(env.fs.exists(at: file1))

        // 2. file2 原路径出现冲突条目，拒绝还原并保留废纸篓对象
        env.fs.putFile(path: file2, fileID: 888, size: 64, modifiedAt: Self.baseDate)
        do {
            _ = try await undoActor.restore(operationID: manifest.id, itemID: manifest.items[1].id)
            XCTFail("目标冲突时禁止覆盖还原")
        } catch let error as SpaceGuardError {
            guard case .restoreConflict = error else {
                XCTFail("期望 restoreConflict，实际为: \(error)")
                return
            }
        }
        if let trash2 = executed.operation.outcomes[1].trashPath {
            XCTAssertTrue(env.fs.exists(at: trash2))
        }
        try await undoActor.close()
    }

    // MARK: - 8. 多实例并发与领取后重读权威账本幂等回归

    func testMultiInstanceDeletionExecutorsDoNotDoubleTrashAndReturnIdempotently() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/multi-del.bin"
        env.fs.putFile(path: filePath, fileID: 901, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executorA = try makeExecutor(env: env, authority: authority)
        let executorB = try makeExecutor(env: env, authority: authority)

        // 两个独立执行器实例共享同一数据库与对账日志并发执行同一清单：
        // 至少 1 个成功完成，另一个要么重读权威账本后幂等返回，要么在飞行窗口被独占领取锁拒绝
        var completedResults: [DeletionExecutionResult] = []
        var contentionErrors: [Error] = []
        await withTaskGroup(of: Result<DeletionExecutionResult, Error>.self) { group in
            group.addTask {
                do { return .success(try await executorA.execute(manifest: manifest, authorization: auth)) }
                catch { return .failure(error) }
            }
            group.addTask {
                do { return .success(try await executorB.execute(manifest: manifest, authorization: auth)) }
                catch { return .failure(error) }
            }
            for await outcome in group {
                switch outcome {
                case let .success(res): completedResults.append(res)
                case let .failure(err): contentionErrors.append(err)
                }
            }
        }

        XCTAssertGreaterThanOrEqual(completedResults.count, 1)
        XCTAssertTrue(completedResults.allSatisfy { $0.operation.status == .completed })
        for err in contentionErrors {
            guard let sgErr = err as? SpaceGuardError, case .storageError = sgErr else {
                XCTFail("并发竞争仅允许独占领取/主键冲突保护报错，实际为: \(err)")
                return
            }
        }
        // 适配器仅被调用 1 次，绝不重复移入废纸篓
        XCTAssertEqual(env.trashAdapter.movedPaths, [filePath])
        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)

        // 已记账后另一实例再次进入执行仍幂等返回，不重复调用适配器
        let replay = try await executorB.execute(manifest: manifest, authorization: auth)
        XCTAssertEqual(replay.operation.status, .completed)
        XCTAssertEqual(env.trashAdapter.movedPaths, [filePath])

        try await executorA.close()
        try await executorB.close()
    }

    func testMultiInstanceUndoExecutorsDoNotDoubleRestoreAndReturnIdempotently() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/multi-undo.bin"
        env.fs.putFile(path: filePath, fileID: 902, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        _ = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        let countingUndoAdapter = CountingUndoRestoreAdapter(inner: env.undoAdapter)
        let undoA = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingUndoAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            denylist: env.denylist
        )
        let undoB = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingUndoAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            denylist: env.denylist
        )

        let itemID = manifest.items[0].id
        var restoredOutcomes: [OperationItemOutcome] = []
        var contentionErrors: [Error] = []
        await withTaskGroup(of: Result<OperationItemOutcome, Error>.self) { group in
            group.addTask {
                do { return .success(try await undoA.restore(operationID: manifest.id, itemID: itemID)) }
                catch { return .failure(error) }
            }
            group.addTask {
                do { return .success(try await undoB.restore(operationID: manifest.id, itemID: itemID)) }
                catch { return .failure(error) }
            }
            for await outcome in group {
                switch outcome {
                case let .success(res): restoredOutcomes.append(res)
                case let .failure(err): contentionErrors.append(err)
                }
            }
        }

        XCTAssertGreaterThanOrEqual(restoredOutcomes.count, 1)
        XCTAssertTrue(restoredOutcomes.allSatisfy { $0.status == .restored })
        for err in contentionErrors {
            guard let sgErr = err as? SpaceGuardError, case .storageError = sgErr else {
                XCTFail("并发竞争仅允许 undoInFlight 独占领取保护报错，实际为: \(err)")
                return
            }
        }
        // 还原适配器仅被调用 1 次，后到实例重读权威账本后幂等返回
        XCTAssertEqual(countingUndoAdapter.restoreCount, 1)
        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)

        // 再次调用依然幂等返回且计数不变
        let idempotentAgain = try await undoB.restore(operationID: manifest.id, itemID: itemID)
        XCTAssertEqual(idempotentAgain.status, .restored)
        XCTAssertEqual(countingUndoAdapter.restoreCount, 1)

        try await undoA.close()
        try await undoB.close()
    }

    func testAuthorizationExpirationAfterLedgerReloadReleasesClaimAndSkipsAdapter() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/expire-after-reload.bin"
        env.fs.putFile(path: filePath, fileID: 950, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        // 前 3 次时钟调用（采样前、采样后、claimInFlight）未过期；
        // 第 4 次（reloadOperation 返回后、调用 moveToTrash 前的复核）推进到过期时间（+600s > 300s TTL）
        let steppingClock = SteppingClock(
            dates: [
                Self.baseDate,
                Self.baseDate,
                Self.baseDate,
                Self.baseDate.addingTimeInterval(600)
            ]
        )

        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            denylist: env.denylist,
            clock: { steppingClock.next() }
        )

        let result = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        // 绝不调用适配器，释放当前 inFlight 领取，条目记为 skipped
        XCTAssertTrue(env.trashAdapter.movedPaths.isEmpty)
        XCTAssertTrue(env.fs.exists(at: filePath))
        XCTAssertEqual(result.operation.outcomes.first?.status, .skipped)
        XCTAssertEqual(result.operation.status, .cancelled)
        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)
    }

    // MARK: - 夹具辅助

    private struct TestEnvironment {
        let databaseURL: URL
        let fs: InMemoryFileSystem
        let probe: InMemoryTargetProbe
        let trashAdapter: InMemoryTrashAdapter
        let undoAdapter: InMemoryUndoRestoreAdapter
        let destinationChecker: InMemoryDestinationChecker
        let denylist: HardcodedDenylist
    }

    private func makeTestEnvironment() throws -> TestEnvironment {
        guard let root = tempRootURL else {
            throw SpaceGuardError.storageError(reason: "临时测试根目录未初始化")
        }
        let fs = InMemoryFileSystem()
        return TestEnvironment(
            databaseURL: root.appendingPathComponent("ledger.sqlite"),
            fs: fs,
            probe: InMemoryTargetProbe(fs: fs),
            trashAdapter: InMemoryTrashAdapter(fs: fs),
            undoAdapter: InMemoryUndoRestoreAdapter(fs: fs),
            destinationChecker: InMemoryDestinationChecker(fs: fs),
            denylist: HardcodedDenylist(homeDirectory: Self.testHome)
        )
    }

    private func makeExecutor(
        env: TestEnvironment,
        authority: AuthorizationAuthority,
        trashAdapter: (any TrashAdapting)? = nil,
        capacityMeasurer: any VolumeCapacityMeasuring = UnavailableCapacityMeasurer()
    ) throws -> DeletionExecutorActor {
        try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: trashAdapter ?? env.trashAdapter,
            capacityMeasurer: capacityMeasurer,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
    }

    private func makeUndoExecutor(env: TestEnvironment) throws -> UndoExecutorActor {
        try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: env.undoAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            denylist: env.denylist
        )
    }

    private func buildManifest(
        from fs: InMemoryFileSystem,
        paths: [String],
        estimatedBytes: [Int64?]
    ) throws -> OperationManifest {
        var candidates: [DeletionCandidate] = []
        for (idx, path) in paths.enumerated() {
            guard let entry = fs.entry(at: path) else {
                throw SpaceGuardError.toctouMismatch(path: path, reason: "内存测试文件不存在")
            }
            candidates.append(
                DeletionCandidate(
                    identity: entry.identity,
                    canonicalPath: path,
                    resolvedPath: entry.resolvedPath,
                    fileType: entry.fileType,
                    logicalBytes: entry.logicalBytes,
                    estimatedReclaimableBytes: estimatedBytes[idx],
                    modifiedAt: entry.modifiedAt,
                    riskLevel: .r1,
                    isSelected: true
                )
            )
        }
        return try ManifestBuilder.build(
            from: candidates,
            operationType: .cleanup,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            createdAt: Self.baseDate
        )
    }

    private func assertThrowsStorageError(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("期望抛出 SpaceGuardError.storageError")
        } catch let error as SpaceGuardError {
            guard case .storageError = error else {
                XCTFail("期望 storageError，实际为: \(error)")
                return
            }
        } catch {
            XCTFail("期望 SpaceGuardError.storageError，实际为: \(error)")
        }
    }

    private func issueR1Authorization(
        authority: AuthorizationAuthority,
        manifest: OperationManifest
    ) async throws -> DeletionAuthorization {
        let confirmation = RiskConfirmation(manifest: manifest, isR1Confirmed: true, confirmedAt: Self.baseDate)
        return try await authority.issue(
            manifest: manifest,
            confirmation: confirmation,
            now: Self.baseDate,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome)
        )
    }
}

// MARK: - 无真实磁盘副作用的内存/注入替身

private final class InMemoryFileSystem: @unchecked Sendable {
    struct Entry {
        let identity: FileIdentity
        let fileType: FileEntryType
        let logicalBytes: Int64
        let modifiedAt: Date
        var resolvedPath: String?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func putFile(
        path: String,
        volumeID: UInt64 = 1,
        fileID: UInt64,
        fileType: FileEntryType = .regularFile,
        size: Int64,
        modifiedAt: Date
    ) {
        lock.withLock {
            entries[path] = Entry(
                identity: FileIdentity(volumeID: volumeID, fileID: fileID),
                fileType: fileType,
                logicalBytes: size,
                modifiedAt: modifiedAt,
                resolvedPath: path
            )
        }
    }

    func setResolvedPathOverride(path: String, resolvedPath: String?) {
        lock.withLock {
            entries[path]?.resolvedPath = resolvedPath
        }
    }

    func exists(at path: String) -> Bool {
        lock.withLock { entries[path] != nil }
    }

    func entry(at path: String) -> Entry? {
        lock.withLock { entries[path] }
    }

    func move(from source: String, to destination: String) throws {
        try lock.withLock {
            guard let item = entries[source] else {
                throw SpaceGuardError.systemCallFailed(operation: "inMemoryMove", path: source, errnoCode: ENOENT)
            }
            guard entries[destination] == nil else {
                throw SpaceGuardError.restoreConflict(originalPath: destination, trashPath: source)
            }
            entries.removeValue(forKey: source)
            var moved = item
            moved.resolvedPath = destination
            entries[destination] = moved
        }
    }
}

private struct InMemoryTargetProbe: ReadOnlyTargetProbing {
    let fs: InMemoryFileSystem

    func probe(item: OperationManifestItem) throws -> LiveTargetObservation? {
        guard let entry = fs.entry(at: item.canonicalPath) else {
            return nil
        }
        return LiveTargetObservation(
            resolvedPath: entry.resolvedPath,
            observedIdentity: entry.identity,
            observedFileType: entry.fileType,
            observedLogicalBytes: entry.logicalBytes,
            observedModifiedAt: entry.modifiedAt
        )
    }
}

private final class InMemoryTrashAdapter: TrashAdapting, @unchecked Sendable {
    private let lock = NSLock()
    private let fs: InMemoryFileSystem
    private let onTrashed: (@Sendable (String) -> Void)?
    private var history: [String] = []

    init(fs: InMemoryFileSystem, onTrashed: (@Sendable (String) -> Void)? = nil) {
        self.fs = fs
        self.onTrashed = onTrashed
    }

    var movedPaths: [String] {
        lock.withLock { history }
    }

    func moveToTrash(at verifiedPath: String) throws -> String {
        let name = URL(fileURLWithPath: verifiedPath).lastPathComponent
        let trashPath = "/Users/alice/.Trash/\(UUID().uuidString)-\(name)"
        try fs.move(from: verifiedPath, to: trashPath)
        lock.withLock { history.append(verifiedPath) }
        onTrashed?(verifiedPath)
        return trashPath
    }
}

private struct StubTrashAdapter: TrashAdapting {
    let handler: @Sendable (String) throws -> String

    func moveToTrash(at verifiedPath: String) throws -> String {
        try handler(verifiedPath)
    }
}

private struct StubUndoRestoreAdapter: UndoRestoreAdapting {
    let handler: @Sendable (String, String) throws -> Void

    func restoreItem(from trashPath: String, to originalPath: String) throws {
        try handler(trashPath, originalPath)
    }
}

private struct InMemoryUndoRestoreAdapter: UndoRestoreAdapting {
    let fs: InMemoryFileSystem

    func restoreItem(from trashPath: String, to originalPath: String) throws {
        try fs.move(from: trashPath, to: originalPath)
    }
}

private final class CountingUndoRestoreAdapter: UndoRestoreAdapting, @unchecked Sendable {
    private let lock = NSLock()
    private let inner: any UndoRestoreAdapting
    private var count = 0

    init(inner: any UndoRestoreAdapting) {
        self.inner = inner
    }

    var restoreCount: Int {
        lock.withLock { count }
    }

    func restoreItem(from trashPath: String, to originalPath: String) throws {
        try inner.restoreItem(from: trashPath, to: originalPath)
        lock.withLock { count += 1 }
    }
}

private struct InMemoryDestinationChecker: UndoDestinationChecking {
    let fs: InMemoryFileSystem

    func validateDestinationSafeForRestore(originalPath: String, trashPath: String) throws {
        if fs.exists(at: originalPath) {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
    }
}

private final class SequenceCapacityMeasurer: VolumeCapacityMeasuring, @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [Int64?]

    init(readings: [Int64?]) {
        self.readings = readings
    }

    func availableCapacityBytes(forPath path: String) -> Int64? {
        lock.withLock {
            guard !readings.isEmpty else { return nil }
            return readings.removeFirst()
        }
    }
}

private struct UnavailableCapacityMeasurer: VolumeCapacityMeasuring {
    func availableCapacityBytes(forPath path: String) -> Int64? { nil }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [Date]
    private var lastDate: Date

    init(dates: [Date]) {
        self.dates = dates
        self.lastDate = dates.last ?? Date()
    }

    func next() -> Date {
        lock.withLock {
            guard !dates.isEmpty else { return lastDate }
            let value = dates.removeFirst()
            lastDate = value
            return value
        }
    }
}
