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

    // MARK: - 9. 隔离临时目录与跨重启 SQLite 账本集成验收 (#65)

    func testRealTempDirectoryTOCTOUDriftRejectsDeletionAndPreservesDiskFile() async throws {
        let env = try makeRealDiskEnvironment()
        let inodeDriftURL = env.workDir.appendingPathComponent("drift-inode.bin")
        let sizeDriftURL = env.workDir.appendingPathComponent("drift-size.bin")
        let symlinkDriftURL = env.workDir.appendingPathComponent("drift-symlink.bin")
        let outsideTargetURL = env.workDir.appendingPathComponent("outside-target.bin")

        try Data(repeating: 0x11, count: 1024).write(to: inodeDriftURL)
        try Data(repeating: 0x22, count: 512).write(to: sizeDriftURL)
        try Data(repeating: 0x33, count: 256).write(to: symlinkDriftURL)
        try Data(repeating: 0x44, count: 256).write(to: outsideTargetURL)

        let manifest = try buildManifestFromRealDisk(
            paths: [inodeDriftURL.path, sizeDriftURL.path, symlinkDriftURL.path],
            estimatedBytes: [1024, 512, 256],
            denylist: env.denylist
        )
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest, denylist: env.denylist)

        // 先用真实 PosixReadOnlyTargetProbe 执行只读预检，确认授权前状态一致
        let preflight = PreflightVerifier(clock: { Self.baseDate })
        let posixProbe = PosixReadOnlyTargetProbe()
        for item in manifest.items {
            let evidence = try await preflight.verifyBeforeExecution(
                manifest: manifest,
                authority: authority,
                authorization: auth,
                itemID: item.id,
                probe: posixProbe,
                denylist: env.denylist
            )
            XCTAssertEqual(evidence.itemID, item.id)
        }

        // 执行前在真实磁盘上篡改三个目标：更换 inode、修改大小与内容、替换为符号链接
        try FileManager.default.removeItem(at: inodeDriftURL)
        try Data(repeating: 0x11, count: 1024).write(to: inodeDriftURL)

        try Data(repeating: 0x22, count: 768).write(to: sizeDriftURL)

        try FileManager.default.removeItem(at: symlinkDriftURL)
        try FileManager.default.createSymbolicLink(atPath: symlinkDriftURL.path, withDestinationPath: outsideTargetURL.path)

        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: PosixReadOnlyTargetProbe(),
            trashAdapter: env.trashAdapter,
            capacityMeasurer: SystemVolumeCapacityMeasurer(),
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        let result = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        XCTAssertEqual(result.operation.status, .failed)
        XCTAssertEqual(result.operation.outcomes.map(\.status), [.toctouMismatch, .toctouMismatch, .toctouMismatch])
        XCTAssertTrue(result.operation.outcomes.allSatisfy { $0.trashPath == nil && $0.error != nil })
        XCTAssertTrue(env.trashAdapter.movedDestinations.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.trashDir.path), [])

        // 三个原路径目标均必须保留在原位置
        var st = stat()
        XCTAssertEqual(lstat(inodeDriftURL.path, &st), 0)
        XCTAssertEqual(lstat(sizeDriftURL.path, &st), 0)
        XCTAssertEqual(lstat(symlinkDriftURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)

        // 重开 SQLite 账本验证失败结果已持久化
        let reopenedLedger = try FeatureLedger(databaseURL: env.databaseURL)
        let persisted = try await reopenedLedger.operation(id: manifest.id)
        try await reopenedLedger.close()
        XCTAssertEqual(persisted?.status, .failed)
        XCTAssertEqual(persisted?.outcomes.map(\.status), [.toctouMismatch, .toctouMismatch, .toctouMismatch])
    }

    func testRealTempDirectoryPartialFailureDoesNotMaskSiblingsAndRecordsAccurately() async throws {
        let env = try makeRealDiskEnvironment()
        let ok1URL = env.workDir.appendingPathComponent("ok-1.bin")
        let drift2URL = env.workDir.appendingPathComponent("drift-2.bin")
        let missing3URL = env.workDir.appendingPathComponent("missing-3.bin")
        let ok4URL = env.workDir.appendingPathComponent("ok-4.bin")

        let ok1Data = Data("ok-1-payload".utf8)
        let ok4Data = Data("ok-4-payload".utf8)
        try ok1Data.write(to: ok1URL)
        try Data("before-drift".utf8).write(to: drift2URL)
        try Data("will-vanish".utf8).write(to: missing3URL)
        try ok4Data.write(to: ok4URL)

        let manifest = try buildManifestFromRealDisk(
            paths: [ok1URL.path, drift2URL.path, missing3URL.path, ok4URL.path],
            estimatedBytes: [Int64(ok1Data.count), 12, 11, Int64(ok4Data.count)],
            denylist: env.denylist
        )
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest, denylist: env.denylist)

        // 仅破坏第 2 项（内容大小漂移）和第 3 项（执行前已消失）
        let driftedData = Data("after-drift-longer-payload".utf8)
        try driftedData.write(to: drift2URL)
        try FileManager.default.removeItem(at: missing3URL)

        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: PosixReadOnlyTargetProbe(),
            trashAdapter: env.trashAdapter,
            capacityMeasurer: SystemVolumeCapacityMeasurer(),
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        let result = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        XCTAssertEqual(result.operation.status, .partiallyCompleted)
        XCTAssertEqual(result.operation.outcomes.map(\.status), [.completed, .toctouMismatch, .toctouMismatch, .completed])
        XCTAssertNil(result.operation.actualFreedBytes)
        XCTAssertTrue(result.pendingReconciliationRecords.isEmpty)

        // 合法条目真实移入隔离废纸篓且内容完整，失败条目不受掩盖并保留真实原因
        let trash1 = try XCTUnwrap(result.operation.outcomes[0].trashPath)
        let trash4 = try XCTUnwrap(result.operation.outcomes[3].trashPath)
        XCTAssertTrue(trash1.hasPrefix(env.trashDir.path))
        XCTAssertTrue(trash4.hasPrefix(env.trashDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ok1URL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ok4URL.path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: trash1)), ok1Data)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: trash4)), ok4Data)

        XCTAssertEqual(try Data(contentsOf: drift2URL), driftedData)
        XCTAssertNotNil(result.operation.outcomes[1].error)
        XCTAssertNotNil(result.operation.outcomes[2].error)
    }

    func testRealIsolatedTrashNonOverwritingUndoConflictAndSuccess() async throws {
        let env = try makeRealDiskEnvironment()
        let okURL = env.workDir.appendingPathComponent("undo-ok.bin")
        let conflictFileURL = env.workDir.appendingPathComponent("undo-conflict-file.bin")
        let conflictDanglingURL = env.workDir.appendingPathComponent("undo-conflict-dangling.bin")

        let okPayload = Data("restore-me-safely".utf8)
        let conflictFilePayload = Data("original-in-trash-1".utf8)
        let conflictDanglingPayload = Data("original-in-trash-2".utf8)
        try okPayload.write(to: okURL)
        try conflictFilePayload.write(to: conflictFileURL)
        try conflictDanglingPayload.write(to: conflictDanglingURL)

        let manifest = try buildManifestFromRealDisk(
            paths: [okURL.path, conflictFileURL.path, conflictDanglingURL.path],
            estimatedBytes: [
                Int64(okPayload.count),
                Int64(conflictFilePayload.count),
                Int64(conflictDanglingPayload.count)
            ],
            denylist: env.denylist
        )
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest, denylist: env.denylist)

        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: PosixReadOnlyTargetProbe(),
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        let executed = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()
        XCTAssertEqual(executed.operation.status, .completed)

        let undoActor = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: env.undoAdapter,
            probe: PosixReadOnlyTargetProbe(),
            destinationChecker: PosixUndoDestinationChecker(),
            denylist: env.denylist,
            clock: { Self.baseDate }
        )

        // 1. 无冲突条目真实还原成功
        let restoredOK = try await undoActor.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        XCTAssertEqual(restoredOK.status, .restored)
        XCTAssertEqual(try Data(contentsOf: okURL), okPayload)
        if let trashOK = executed.operation.outcomes[0].trashPath {
            XCTAssertFalse(FileManager.default.fileExists(atPath: trashOK))
        }

        // 2. 原路径被普通文件占用 -> 拒绝覆盖，保留占用文件与隔离废纸篓文件
        let occupierData = Data("new-occupier".utf8)
        try occupierData.write(to: conflictFileURL)
        do {
            _ = try await undoActor.restore(operationID: manifest.id, itemID: manifest.items[1].id)
            XCTFail("原路径存在占用文件时必须拒绝覆盖撤销")
        } catch let error as SpaceGuardError {
            guard case .restoreConflict = error else {
                XCTFail("期望 restoreConflict，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(try Data(contentsOf: conflictFileURL), occupierData)
        let trashConflict1 = try XCTUnwrap(executed.operation.outcomes[1].trashPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: trashConflict1)), conflictFilePayload)

        // 3. 原路径被悬空符号链接占用 -> PosixUndoDestinationChecker 通过 lstat 捕获并拒绝覆盖
        let missingTarget = env.workDir.appendingPathComponent("nonexistent-target").path
        try FileManager.default.createSymbolicLink(atPath: conflictDanglingURL.path, withDestinationPath: missingTarget)
        do {
            _ = try await undoActor.restore(operationID: manifest.id, itemID: manifest.items[2].id)
            XCTFail("原路径存在悬空软链时必须拒绝覆盖撤销")
        } catch let error as SpaceGuardError {
            guard case .restoreConflict = error else {
                XCTFail("期望 restoreConflict，实际为: \(error)")
                return
            }
        }
        var linkStat = stat()
        XCTAssertEqual(lstat(conflictDanglingURL.path, &linkStat), 0)
        XCTAssertEqual(linkStat.st_mode & S_IFMT, S_IFLNK)
        let trashConflict2 = try XCTUnwrap(executed.operation.outcomes[2].trashPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: trashConflict2)), conflictDanglingPayload)
        try await undoActor.close()

        // 验证 SQLite 账本中冲突条目仍保持 .completed，未错误转为 .restored
        let ledger = try FeatureLedger(databaseURL: env.databaseURL)
        let persisted = try await ledger.operation(id: manifest.id)
        try await ledger.close()
        XCTAssertEqual(persisted?.outcomes.map(\.status), [.restored, .completed, .completed])
    }

    func testCrossRestartPendingTransactionReconciliationWithReopenedSQLiteAndActors() async throws {
        let env = try makeRealDiskEnvironment()
        let restart1URL = env.workDir.appendingPathComponent("restart-1.bin")
        let restart2URL = env.workDir.appendingPathComponent("restart-2.bin")
        let restart3URL = env.workDir.appendingPathComponent("restart-3.bin")

        let data1 = Data("payload-restart-1".utf8)
        let data2 = Data("payload-restart-2".utf8)
        let data3 = Data("payload-restart-3".utf8)
        try data1.write(to: restart1URL)
        try data2.write(to: restart2URL)
        try data3.write(to: restart3URL)

        let op1Manifest = try buildManifestFromRealDisk(
            paths: [restart1URL.path, restart2URL.path],
            estimatedBytes: [Int64(data1.count), Int64(data2.count)],
            denylist: env.denylist
        )
        let op2Manifest = try buildManifestFromRealDisk(
            paths: [restart3URL.path],
            estimatedBytes: [Int64(data3.count)],
            denylist: env.denylist
        )

        // 第一阶段：第一组 Actor 实例执行部分步骤与模拟记账前崩溃，随后全部关闭释放
        do {
            let authority1 = AuthorizationAuthority()
            let auth1 = try await issueR1Authorization(authority: authority1, manifest: op1Manifest, denylist: env.denylist)
            let auth2 = try await issueR1Authorization(authority: authority1, manifest: op2Manifest, denylist: env.denylist)

            let executor1 = try DeletionExecutorActor(
                databaseURL: env.databaseURL,
                authority: authority1,
                probe: PosixReadOnlyTargetProbe(),
                trashAdapter: env.trashAdapter,
                capacityMeasurer: UnavailableCapacityMeasurer(),
                denylist: env.denylist,
                clock: { Self.baseDate }
            )
            let partial = try await executor1.execute(manifest: op1Manifest, authorization: auth1, stepLimit: 1)
            XCTAssertEqual(partial.operation.status, .pending)
            XCTAssertEqual(partial.operation.outcomes.map(\.status), [.completed, .pending])
            try await executor1.close()

            let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
            let crashExecutor = try DeletionExecutorActor(
                databaseURL: env.databaseURL,
                authority: authority1,
                probe: PosixReadOnlyTargetProbe(),
                trashAdapter: env.trashAdapter,
                capacityMeasurer: UnavailableCapacityMeasurer(),
                reconciliationJournal: journal,
                denylist: env.denylist,
                clock: { Self.baseDate },
                beforeLedgerCommitHook: { outcome in
                    if outcome.status == .completed {
                        throw SpaceGuardError.storageError(reason: "模拟移入隔离废纸篓后进程异常终止")
                    }
                }
            )
            await assertThrowsStorageError {
                _ = try await crashExecutor.execute(manifest: op2Manifest, authorization: auth2)
            }
            try await crashExecutor.close()
        }

        // 第二阶段：模拟重启，重新打开同一临时 SQLite 数据库并构造全新 Actor 实例完成对账与断点续跑
        let journalAfterRestart = ReconciliationJournal(
            journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL)
        )
        let pendingOp2Records = try journalAfterRestart.records(forOperationID: op2Manifest.id)
        XCTAssertEqual(pendingOp2Records.count, 1)
        let pendingRecord = try XCTUnwrap(pendingOp2Records.first)
        XCTAssertEqual(pendingRecord.state, .movedPendingLedger)
        let pendingTrashPath = try XCTUnwrap(pendingRecord.trashPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingTrashPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restart3URL.path))

        let authority2 = AuthorizationAuthority()
        let restartedAuth1 = try await issueR1Authorization(authority: authority2, manifest: op1Manifest, denylist: env.denylist)
        let restartedAuth2 = try await issueR1Authorization(authority: authority2, manifest: op2Manifest, denylist: env.denylist)

        let executor2 = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority2,
            probe: PosixReadOnlyTargetProbe(),
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            reconciliationJournal: journalAfterRestart,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )

        // 存在未决对账记录时，新实例必须拒绝直接重做 op2
        await assertThrowsStorageError {
            _ = try await executor2.execute(manifest: op2Manifest, authorization: restartedAuth2)
        }

        // 对账确认隔离废纸篓文件存在后，向重建的 FeatureLedger 补记账并结清对账日志
        let ledger2 = try FeatureLedger(databaseURL: env.databaseURL)
        let op1BeforeResume = try await ledger2.operation(id: op1Manifest.id)
        let op2BeforeReconcile = try await ledger2.operation(id: op2Manifest.id)
        XCTAssertEqual(op1BeforeResume?.status, .pending)
        XCTAssertEqual(op2BeforeReconcile?.status, .pending)
        XCTAssertEqual(op2BeforeReconcile?.outcomes.first?.status, .pending)

        try await ledger2.recordOperationProgress(
            id: op2Manifest.id,
            outcomes: [
                OperationItemOutcome(
                    itemID: op2Manifest.items[0].id,
                    status: .completed,
                    trashPath: pendingTrashPath,
                    error: nil
                )
            ],
            finalStatus: .completed,
            measuredFreedBytes: nil
        )
        try journalAfterRestart.settle(operationID: op2Manifest.id, itemID: op2Manifest.items[0].id)
        try await ledger2.close()

        // 结清对账后，重启后的执行器对 op2 幂等返回 .completed，且对 op1 断点续跑完成第 2 项
        let op2Replayed = try await executor2.execute(manifest: op2Manifest, authorization: restartedAuth2)
        XCTAssertEqual(op2Replayed.operation.status, .completed)

        let op1Resumed = try await executor2.execute(manifest: op1Manifest, authorization: restartedAuth1)
        XCTAssertEqual(op1Resumed.operation.status, .completed)
        XCTAssertEqual(op1Resumed.operation.outcomes.map(\.status), [.completed, .completed])
        XCTAssertEqual(env.trashAdapter.movedDestinations.count, 3)
        try await executor2.close()

        // 构造全新 UndoExecutorActor 验证跨重启对账与断点续跑后的两条事务均可真实安全撤销
        let undoActor2 = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: env.undoAdapter,
            probe: PosixReadOnlyTargetProbe(),
            destinationChecker: PosixUndoDestinationChecker(),
            reconciliationJournal: journalAfterRestart,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        let restored1 = try await undoActor2.restore(operationID: op1Manifest.id, itemID: op1Manifest.items[0].id)
        let restored3 = try await undoActor2.restore(operationID: op2Manifest.id, itemID: op2Manifest.items[0].id)
        try await undoActor2.close()

        XCTAssertEqual(restored1.status, .restored)
        XCTAssertEqual(restored3.status, .restored)
        XCTAssertEqual(try Data(contentsOf: restart1URL), data1)
        XCTAssertEqual(try Data(contentsOf: restart3URL), data3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restart2URL.path))

        // 最终重开账本核对状态一致性
        let finalLedger = try FeatureLedger(databaseURL: env.databaseURL)
        let finalOp1 = try await finalLedger.operation(id: op1Manifest.id)
        let finalOp2 = try await finalLedger.operation(id: op2Manifest.id)
        try await finalLedger.close()

        XCTAssertEqual(finalOp1?.outcomes.map(\.status), [.restored, .completed])
        XCTAssertEqual(finalOp2?.outcomes.map(\.status), [.restored])
        XCTAssertTrue(try journalAfterRestart.records(forOperationID: op1Manifest.id).isEmpty)
        XCTAssertTrue(try journalAfterRestart.records(forOperationID: op2Manifest.id).isEmpty)
    }

    func testIsolatedAdaptersRejectOutOfBoundsPathsWithoutInvokingMoveOrStat() throws {
        // 使用纯虚拟路径与回调计数器，绝不访问或 lstat 任何真实用户路径
        let virtualWorkRoot = URL(fileURLWithPath: "/virtual-isolated/work", isDirectory: true)
        let virtualTrashRoot = URL(fileURLWithPath: "/virtual-isolated/trash", isDirectory: true)
        let moveCalls = MoveCallRecorder()

        let trashAdapter = IsolatedDirectoryTrashAdapter.stub(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            moveHandler: { src, dst in
                moveCalls.record(source: src, destination: dst)
            }
        )
        let undoAdapter = IsolatedDirectoryUndoRestoreAdapter.stub(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            moveHandler: { src, dst in
                moveCalls.record(source: src, destination: dst)
            }
        )

        // 1. 越界源路径（个人目录、工作根自身、含 .. 跳转、相对路径）全部被纯词法校验拦截，绝不调用移动回调
        let invalidTrashInputs = [
            "/Users/someone/Secret.txt",
            virtualWorkRoot.path,
            "/virtual-isolated/work/../outside.txt",
            "/virtual-isolated/work/./nested.txt",
            "relative/file.txt",
            ""
        ]
        for invalidPath in invalidTrashInputs {
            XCTAssertThrowsError(try trashAdapter.moveToTrash(at: invalidPath)) { error in
                guard case SpaceGuardError.invalidPath = error else {
                    XCTFail("期望 invalidPath，实际为: \(error)")
                    return
                }
            }
        }
        XCTAssertEqual(moveCalls.count, 0)

        // 合法虚拟工作路径应通过边界校验并触发移动回调，且落点严格位于 virtualTrashRoot 内
        let validTrashDest = try trashAdapter.moveToTrash(at: "/virtual-isolated/work/cache.bin")
        XCTAssertTrue(validTrashDest.hasPrefix(virtualTrashRoot.path + "/"))
        XCTAssertEqual(moveCalls.count, 1)

        // 2. 撤销适配器越界校验：源必须在 trashRoot 内、目标必须在 workingRoot 内（非根自身、无 ..）
        let invalidUndoPairs: [(trash: String, original: String)] = [
            ("/Users/someone/.Trash/Secret.txt", "/virtual-isolated/work/cache.bin"),
            (virtualTrashRoot.path, "/virtual-isolated/work/cache.bin"),
            ("/virtual-isolated/trash/../escape.bin", "/virtual-isolated/work/cache.bin"),
            ("/virtual-isolated/trash/item.bin", "/Users/someone/Secret.txt"),
            ("/virtual-isolated/trash/item.bin", virtualWorkRoot.path),
            ("/virtual-isolated/trash/item.bin", "/virtual-isolated/work/../pwned.txt")
        ]
        for pair in invalidUndoPairs {
            XCTAssertThrowsError(try undoAdapter.restoreItem(from: pair.trash, to: pair.original)) { error in
                guard case SpaceGuardError.invalidPath = error else {
                    XCTFail("期望 invalidPath，实际为: \(error)")
                    return
                }
            }
        }
        XCTAssertEqual(moveCalls.count, 1)

        // 合法虚拟还原路径应通过边界校验并触发还原回调
        try undoAdapter.restoreItem(from: validTrashDest, to: "/virtual-isolated/work/cache.bin")
        XCTAssertEqual(moveCalls.count, 2)
    }

    func testRealModeBoundaryValidatorFailsClosedWhenRootOrParentUnresolvedAndStubModeNeverResolvesDisk() throws {
        let virtualWorkRoot = URL(fileURLWithPath: "/virtual-isolated/work", isDirectory: true)
        let virtualTrashRoot = URL(fileURLWithPath: "/virtual-isolated/trash", isDirectory: true)
        let moveCalls = MoveCallRecorder()

        // 1. 替身模式（.stub）：init 与校验全程绝不调用任何磁盘解析器或 FileManager 移动
        let stubTrash = IsolatedDirectoryTrashAdapter.stub(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            moveHandler: { src, dst in moveCalls.record(source: src, destination: dst) }
        )
        let stubUndo = IsolatedDirectoryUndoRestoreAdapter.stub(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            moveHandler: { src, dst in moveCalls.record(source: src, destination: dst) }
        )
        let stubDest = try stubTrash.moveToTrash(at: "/virtual-isolated/work/stub.bin")
        try stubUndo.restoreItem(from: stubDest, to: "/virtual-isolated/work/stub.bin")
        XCTAssertEqual(moveCalls.count, 2)

        // 2. 真实模式（.real）：若工作根无法解析，必须立即 Fail-Closed 拒绝且绝不退化成仅词法校验
        let resolverCalls = MoveCallRecorder()
        let missingWorkRootResolver: @Sendable (String) -> String? = { path in
            resolverCalls.record(source: path, destination: "resolve")
            if path == virtualWorkRoot.path { return nil }
            return path
        }
        let realTrashMissingWork = IsolatedDirectoryTrashAdapter.real(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            resolver: missingWorkRootResolver,
            moveHandler: { src, dst in moveCalls.record(source: src, destination: dst) }
        )
        // init 不应触发任何解析调用
        XCTAssertEqual(resolverCalls.count, 0)

        XCTAssertThrowsError(try realTrashMissingWork.moveToTrash(at: "/virtual-isolated/work/a.bin")) { error in
            guard case SpaceGuardError.invalidPath = error else {
                XCTFail("工作根无法解析时必须拒绝，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(moveCalls.count, 2)
        XCTAssertGreaterThan(resolverCalls.count, 0)

        // 3. 真实模式下若回收根无法解析，同样必须立即 Fail-Closed 拒绝且不调用移动
        let missingTrashRootResolver: @Sendable (String) -> String? = { path in
            if path == virtualTrashRoot.path { return nil }
            return path
        }
        let realTrashMissingTrash = IsolatedDirectoryTrashAdapter.real(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            resolver: missingTrashRootResolver,
            moveHandler: { src, dst in moveCalls.record(source: src, destination: dst) }
        )
        XCTAssertThrowsError(try realTrashMissingTrash.moveToTrash(at: "/virtual-isolated/work/a.bin")) { error in
            guard case SpaceGuardError.invalidPath = error else {
                XCTFail("回收根无法解析时必须拒绝，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(moveCalls.count, 2)

        let realUndoMissingTrash = IsolatedDirectoryUndoRestoreAdapter.real(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            resolver: missingTrashRootResolver,
            moveHandler: { src, dst in moveCalls.record(source: src, destination: dst) }
        )
        XCTAssertThrowsError(
            try realUndoMissingTrash.restoreItem(
                from: "/virtual-isolated/trash/a.bin",
                to: "/virtual-isolated/work/a.bin"
            )
        ) { error in
            guard case SpaceGuardError.invalidPath = error else {
                XCTFail("回收根无法解析时撤销必须拒绝，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(moveCalls.count, 2)

        // 4. 真实模式下若根可解析但父目录无法解析或越界逃逸，也必须立即拒绝且不调用移动
        let unresolvedParentResolver: @Sendable (String) -> String? = { path in
            if path == virtualWorkRoot.path || path == virtualTrashRoot.path {
                return path
            }
            return nil
        }
        let realTrashUnresolvedParent = IsolatedDirectoryTrashAdapter.real(
            workingRoot: virtualWorkRoot,
            trashRoot: virtualTrashRoot,
            resolver: unresolvedParentResolver,
            moveHandler: { src, dst in moveCalls.record(source: src, destination: dst) }
        )
        XCTAssertThrowsError(try realTrashUnresolvedParent.moveToTrash(at: "/virtual-isolated/work/sub/a.bin")) { error in
            guard case SpaceGuardError.invalidPath = error else {
                XCTFail("父目录无法解析时必须拒绝，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(moveCalls.count, 2)
    }

    func testExecutionForwardsVerifiedManifestItemAndRefusedSourceIdentityNeverRecordsSuccess() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/unverified-source-exec.bin"
        env.fs.putFile(path: filePath, fileID: 201, size: 2048, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [2048])
        let expectedItem = try XCTUnwrap(manifest.items.first)
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let refusingTrash = RecordingRefusingTrashAdapter()
        let executor = try makeExecutor(env: env, authority: authority, trashAdapter: refusingTrash)
        await assertThrowsStorageError {
            _ = try await executor.execute(manifest: manifest, authorization: auth)
        }
        try await executor.close()

        let recordedCalls = refusingTrash.calls
        XCTAssertEqual(recordedCalls.count, 1)
        XCTAssertEqual(recordedCalls.first?.item, expectedItem)
        XCTAssertEqual(recordedCalls.first?.resolvedPath, filePath)

        let ledger = try FeatureLedger(databaseURL: env.databaseURL)
        let storedOperation = try await ledger.operation(id: manifest.id)
        try await ledger.close()

        XCTAssertEqual(storedOperation?.status, .pending)
        let outcome = try XCTUnwrap(storedOperation?.outcomes.first(where: { $0.itemID == expectedItem.id }))
        XCTAssertEqual(outcome.status, .pending)
        XCTAssertNil(outcome.trashPath)

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let pendingRecords = try journal.records(forOperationID: manifest.id)
        XCTAssertEqual(pendingRecords.count, 1)
        XCTAssertEqual(pendingRecords.first?.state, .unresolvedExecution)
        XCTAssertTrue(env.fs.exists(at: filePath))

        XCTAssertThrowsError(try DisabledTrashAdapter().moveToTrash(verifiedItem: expectedItem, resolvedPath: filePath)) { error in
            guard case let SpaceGuardError.systemCallFailed(operation, path, errnoCode) = error else {
                XCTFail("期望 DisabledTrashAdapter.moveToTrash(verifiedItem:) 返回 systemCallFailed，实际为: \(error)")
                return
            }
            XCTAssertEqual(operation, "trashItem(disabled)")
            XCTAssertEqual(path, filePath)
            XCTAssertEqual(errnoCode, ENOTSUP)
        }
    }

    func testUndoForwardsVerifiedManifestItemAndRefusedSourceIdentityNeverRecordsRestored() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/unverified-source-undo.bin"
        env.fs.putFile(path: filePath, fileID: 202, size: 4096, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [4096])
        let expectedItem = try XCTUnwrap(manifest.items.first)
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let execResult = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()
        XCTAssertEqual(execResult.operation.status, .completed)
        let trashPath = try XCTUnwrap(execResult.operation.outcomes.first(where: { $0.itemID == expectedItem.id })?.trashPath)

        let refusingUndo = RecordingRefusingUndoRestoreAdapter()
        let undoActor = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: refusingUndo,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        await assertThrowsStorageError {
            _ = try await undoActor.restore(operationID: manifest.id, itemID: expectedItem.id)
        }
        try await undoActor.close()

        let recordedCalls = refusingUndo.calls
        XCTAssertEqual(recordedCalls.count, 1)
        XCTAssertEqual(recordedCalls.first?.item, expectedItem)
        XCTAssertEqual(recordedCalls.first?.trashPath, trashPath)
        XCTAssertEqual(recordedCalls.first?.originalPath, filePath)

        let ledger = try FeatureLedger(databaseURL: env.databaseURL)
        let storedOperation = try await ledger.operation(id: manifest.id)
        try await ledger.close()

        let outcome = try XCTUnwrap(storedOperation?.outcomes.first(where: { $0.itemID == expectedItem.id }))
        XCTAssertEqual(outcome.status, .completed)
        XCTAssertEqual(outcome.trashPath, trashPath)

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let pendingRecords = try journal.records(forOperationID: manifest.id)
        XCTAssertEqual(pendingRecords.count, 1)
        XCTAssertEqual(pendingRecords.first?.state, .unresolvedUndo)
        XCTAssertTrue(env.fs.exists(at: trashPath))
        XCTAssertFalse(env.fs.exists(at: filePath))

        XCTAssertThrowsError(try DisabledUndoRestoreAdapter().restoreItem(verifiedItem: expectedItem, from: trashPath, to: filePath)) { error in
            guard case let SpaceGuardError.systemCallFailed(operation, path, errnoCode) = error else {
                XCTFail("期望 DisabledUndoRestoreAdapter.restoreItem(verifiedItem:) 返回 systemCallFailed，实际为: \(error)")
                return
            }
            XCTAssertEqual(operation, "restoreItem(disabled)")
            XCTAssertEqual(path, filePath)
            XCTAssertEqual(errnoCode, ENOTSUP)
        }
    }

    func testRecentOperationsWithReconciliationLoadsJournalSnapshotOnceAndGroupsMultipleOperations() async throws {
        let env = try makeTestEnvironment()
        let authority = AuthorizationAuthority()
        let loadCounter = DiskLoadCounter()
        let journal = ReconciliationJournal(
            journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL),
            onDiskLoad: { loadCounter.increment() }
        )
        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )

        // 连续执行 4 笔独立删除事务并持久化进 FeatureLedger
        var manifests: [OperationManifest] = []
        for idx in 0..<4 {
            let path = "\(Self.testHome)/Library/Caches/com.example.snap/item-\(idx).cache"
            env.fs.putFile(path: path, fileID: UInt64(500 + idx), size: 1024, modifiedAt: Self.baseDate)
            let manifest = try buildManifest(from: env.fs, paths: [path], estimatedBytes: [1024])
            let auth = try await issueR1Authorization(authority: authority, manifest: manifest, denylist: env.denylist)
            let result = try await executor.execute(manifest: manifest, authorization: auth)
            XCTAssertEqual(result.operation.status, .completed)
            manifests.append(manifest)
        }

        // 为第 1 笔与第 3 笔写入未决记录（第 1 笔含 2 条不同 itemID 记录），并写入 1 条无关 operationID 孤立记录
        let extraItemID = UUID()
        let orphanOperationID = UUID()
        try journal.markPendingReconciliation(
            operationID: manifests[0].id,
            itemID: manifests[0].items[0].id,
            originalPath: manifests[0].items[0].canonicalPath,
            state: .movedPendingLedger,
            trashPath: "/virtual-trash/0",
            errorReason: "模拟未决 A1",
            at: Self.baseDate
        )
        try journal.markPendingReconciliation(
            operationID: manifests[0].id,
            itemID: extraItemID,
            originalPath: manifests[0].items[0].canonicalPath + ".extra",
            state: .unresolvedDestination,
            trashPath: nil,
            errorReason: "模拟未决 A2",
            at: Self.baseDate
        )
        try journal.markPendingReconciliation(
            operationID: manifests[2].id,
            itemID: manifests[2].items[0].id,
            originalPath: manifests[2].items[0].canonicalPath,
            state: .unresolvedUndo,
            trashPath: "/virtual-trash/2",
            errorReason: "模拟未决 C1",
            at: Self.baseDate
        )
        try journal.markPendingReconciliation(
            operationID: orphanOperationID,
            itemID: UUID(),
            originalPath: "\(Self.testHome)/Library/Caches/com.example.snap/orphan.cache",
            state: .movedPendingLedger,
            trashPath: "/virtual-trash/orphan",
            errorReason: "孤立记录不应串入已查询操作",
            at: Self.baseDate
        )

        loadCounter.reset()
        let results = try await executor.recentOperationsWithReconciliation(limit: 10)
        try await executor.close()

        // 无论操作条数 N 为多少，均仅执行 1 次跨进程锁内磁盘读取与 JSON 解码
        XCTAssertEqual(loadCounter.count, 1)
        XCTAssertEqual(results.count, 4)
        XCTAssertTrue(results.allSatisfy { $0.observedVolumeDeltaBytes == nil })

        let byOperationID = Dictionary(uniqueKeysWithValues: results.map { ($0.operation.manifest.id, $0) })
        let op0 = try XCTUnwrap(byOperationID[manifests[0].id])
        XCTAssertEqual(Set(op0.pendingReconciliationRecords.map(\.itemID)), [manifests[0].items[0].id, extraItemID])
        XCTAssertEqual(Set(op0.pendingReconciliationRecords.map(\.state)), [.movedPendingLedger, .unresolvedDestination])

        let op1 = try XCTUnwrap(byOperationID[manifests[1].id])
        XCTAssertTrue(op1.pendingReconciliationRecords.isEmpty)

        let op2 = try XCTUnwrap(byOperationID[manifests[2].id])
        XCTAssertEqual(op2.pendingReconciliationRecords.map(\.itemID), [manifests[2].items[0].id])
        XCTAssertEqual(op2.pendingReconciliationRecords.map(\.state), [.unresolvedUndo])

        let op3 = try XCTUnwrap(byOperationID[manifests[3].id])
        XCTAssertTrue(op3.pendingReconciliationRecords.isEmpty)
    }

    func testRecentOperationsWithReconciliationEmptyLedgerCorruptedJournalAndClosedExecutorFailClosed() async throws {
        let env = try makeTestEnvironment()
        let authority = AuthorizationAuthority()
        let loadCounter = DiskLoadCounter()
        let journalURL = ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL)
        let journal = ReconciliationJournal(
            journalURL: journalURL,
            onDiskLoad: { loadCounter.increment() }
        )
        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )

        // 1. 空库 + 首次无对账文件 -> 单次快照后返回空数组
        loadCounter.reset()
        let emptyResults = try await executor.recentOperationsWithReconciliation(limit: 10)
        XCTAssertTrue(emptyResults.isEmpty)
        XCTAssertEqual(loadCounter.count, 1)

        // 2. limit <= 0 -> fail-fast，不触发对账日志磁盘锁
        loadCounter.reset()
        do {
            _ = try await executor.recentOperationsWithReconciliation(limit: 0)
            XCTFail("limit <= 0 必须抛出错误")
        } catch {
            // 期望 fail-fast 抛出参数校验错误
        }
        XCTAssertEqual(loadCounter.count, 0)

        // 3. 空库 + 损坏 JSON 对账日志 -> 仍触发 1 次快照校验并 fail-closed 抛出 storageError
        try Data("{corrupted-json".utf8).write(to: journalURL)
        loadCounter.reset()
        await assertThrowsStorageError {
            _ = try await executor.recentOperationsWithReconciliation(limit: 10)
        }
        XCTAssertEqual(loadCounter.count, 1)

        // 4. 关闭执行器后调用 -> 立即抛出 storageError，不触碰对账日志磁盘锁
        try await executor.close()
        loadCounter.reset()
        await assertThrowsStorageError {
            _ = try await executor.recentOperationsWithReconciliation(limit: 10)
        }
        XCTAssertEqual(loadCounter.count, 0)
    }

    func testRecentOperationsWithReconciliationEmptyLedgerWithPendingJournalFailsClosedWithoutPathLeak() async throws {
        let env = try makeTestEnvironment()
        let authority = AuthorizationAuthority()
        let loadCounter = DiskLoadCounter()
        let journalURL = ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL)
        let journal = ReconciliationJournal(
            journalURL: journalURL,
            onDiskLoad: { loadCounter.increment() }
        )
        let executor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )

        // 1. 真双空正常：首次无对账文件，以及对账文件存在但全部已结清
        loadCounter.reset()
        let initialEmpty = try await executor.recentOperationsWithReconciliation(limit: 10)
        XCTAssertTrue(initialEmpty.isEmpty)
        XCTAssertEqual(loadCounter.count, 1)

        let settledOpID = UUID()
        let settledItemID = UUID()
        try journal.claimInFlight(
            operationID: settledOpID,
            itemID: settledItemID,
            originalPath: "\(Self.testHome)/Library/Caches/settled/item.cache",
            at: Self.baseDate
        )
        try journal.settle(operationID: settledOpID, itemID: settledItemID)
        loadCounter.reset()
        let settledEmpty = try await executor.recentOperationsWithReconciliation(limit: 10)
        XCTAssertTrue(settledEmpty.isEmpty)
        XCTAssertEqual(loadCounter.count, 1)

        // 2. 空账本 + 合成有效未决日志（覆盖 claimInFlight / movedPendingLedger / unresolvedUndo）：
        // 必须单次快照后 fail-closed 抛出「无法核验」且绝不泄露路径、原因或标识
        let secretOpID = UUID()
        let secretItemID = UUID()
        let secretOriginalPath = "\(Self.testHome)/Library/Caches/secret-sentinel-dir/private-token.cache"
        let secretTrashPath = "/virtual-trash/secret-trash-entry"
        let secretErrorReason = "secret-error-detail-991"

        for mode in 0..<3 {
            if mode == 0 {
                try journal.claimInFlight(
                    operationID: secretOpID,
                    itemID: secretItemID,
                    originalPath: secretOriginalPath,
                    at: Self.baseDate
                )
            } else {
                let state: ReconciliationState = mode == 1 ? .movedPendingLedger : .unresolvedUndo
                try journal.markPendingReconciliation(
                    operationID: secretOpID,
                    itemID: secretItemID,
                    originalPath: secretOriginalPath,
                    state: state,
                    trashPath: secretTrashPath,
                    errorReason: secretErrorReason,
                    at: Self.baseDate
                )
            }

            loadCounter.reset()
            do {
                _ = try await executor.recentOperationsWithReconciliation(limit: 10)
                XCTFail("空账本存在未决对账记录（mode=\(mode)）时必须 fail-closed 抛出错误")
            } catch let SpaceGuardError.storageError(reason) {
                XCTAssertTrue(reason.contains("无法核验"), "错误文案应明确历史状态无法核验: \(reason)")
                for forbidden in [
                    "secret-sentinel-dir",
                    "private-token.cache",
                    "secret-trash-entry",
                    "secret-error-detail-991",
                    journalURL.path,
                    secretOpID.uuidString,
                    secretItemID.uuidString
                ] {
                    XCTAssertFalse(reason.contains(forbidden), "错误文案不得泄露敏感信息: \(forbidden)")
                }
            }
            XCTAssertEqual(loadCounter.count, 1)
            try journal.settle(operationID: secretOpID, itemID: secretItemID)
        }
        XCTAssertTrue(env.trashAdapter.movedPaths.isEmpty)

        // 3. 非空分页不中伤：通过临时账本直接写入 2 笔合成操作（不调用 execute 移动文件）
        let olderPath = "\(Self.testHome)/Library/Caches/com.example.ro/older.cache"
        let newerPath = "\(Self.testHome)/Library/Caches/com.example.ro/newer.cache"
        env.fs.putFile(path: olderPath, fileID: 901, size: 512, modifiedAt: Self.baseDate)
        env.fs.putFile(path: newerPath, fileID: 902, size: 1024, modifiedAt: Self.baseDate.addingTimeInterval(10))
        let olderManifest = try buildManifest(from: env.fs, paths: [olderPath], estimatedBytes: [512])
        let newerManifest = try buildManifest(from: env.fs, paths: [newerPath], estimatedBytes: [1024])
        let ledger = try FeatureLedger(databaseURL: env.databaseURL)
        try await ledger.storeOperationManifest(olderManifest)
        try await ledger.storeOperationManifest(newerManifest)
        try await ledger.close()

        let orphanOpID = UUID()
        try journal.markPendingReconciliation(
            operationID: olderManifest.id,
            itemID: olderManifest.items[0].id,
            originalPath: olderPath,
            state: .movedPendingLedger,
            trashPath: "/virtual-trash/older",
            errorReason: "模拟旧记录未决",
            at: Self.baseDate
        )
        try journal.markPendingReconciliation(
            operationID: orphanOpID,
            itemID: UUID(),
            originalPath: secretOriginalPath,
            state: .unresolvedUndo,
            trashPath: secretTrashPath,
            errorReason: secretErrorReason,
            at: Self.baseDate
        )

        loadCounter.reset()
        let pagedResults = try await executor.recentOperationsWithReconciliation(limit: 1)
        XCTAssertEqual(loadCounter.count, 1)
        XCTAssertEqual(pagedResults.count, 1)

        loadCounter.reset()
        let allResults = try await executor.recentOperationsWithReconciliation(limit: 10)
        XCTAssertEqual(loadCounter.count, 1)
        XCTAssertEqual(allResults.count, 2)
        let byID = Dictionary(uniqueKeysWithValues: allResults.map { ($0.operation.manifest.id, $0) })
        XCTAssertEqual(byID[olderManifest.id]?.pendingReconciliationRecords.map(\.itemID), [olderManifest.items[0].id])
        XCTAssertEqual(byID[newerManifest.id]?.pendingReconciliationRecords.isEmpty, true)
        XCTAssertTrue(env.trashAdapter.movedPaths.isEmpty)

        // 4. 损坏日志与关闭执行器保持 fail-closed
        try Data("{corrupted-json".utf8).write(to: journalURL)
        loadCounter.reset()
        await assertThrowsStorageError {
            _ = try await executor.recentOperationsWithReconciliation(limit: 10)
        }
        XCTAssertEqual(loadCounter.count, 1)

        try await executor.close()
        loadCounter.reset()
        await assertThrowsStorageError {
            _ = try await executor.recentOperationsWithReconciliation(limit: 10)
        }
        XCTAssertEqual(loadCounter.count, 0)
    }

    func testReconciliationJournalAllRecordsSnapshotReturnsAllOperationsAndFailsClosedOnCorruption() throws {
        guard let root = tempRootURL else {
            throw SpaceGuardError.storageError(reason: "临时测试根目录未初始化")
        }
        let loadCounter = DiskLoadCounter()
        let journalURL = root.appendingPathComponent("snapshot-test.reconciliation.json")
        let journal = ReconciliationJournal(
            journalURL: journalURL,
            onDiskLoad: { loadCounter.increment() }
        )

        // 1. 首次无文件（ENOENT）返回空数组且仅读取 1 次
        XCTAssertTrue(try journal.allRecordsSnapshot().isEmpty)
        XCTAssertEqual(loadCounter.count, 1)

        // 2. 写入多个不同操作的未决记录后，allRecordsSnapshot 一次返回全量记录
        let opA = UUID()
        let opB = UUID()
        let itemA = UUID()
        let itemB = UUID()
        try journal.claimInFlight(operationID: opA, itemID: itemA, originalPath: "/tmp/a", at: Self.baseDate)
        try journal.claimInFlight(operationID: opB, itemID: itemB, originalPath: "/tmp/b", at: Self.baseDate)

        loadCounter.reset()
        let all = try journal.allRecordsSnapshot()
        XCTAssertEqual(loadCounter.count, 1)
        XCTAssertEqual(Set(all.map(\.operationID)), [opA, opB])
        XCTAssertEqual(Set(all.map(\.itemID)), [itemA, itemB])

        // 3. 写入损坏 JSON -> fail-closed 抛出 storageError
        try Data("{broken".utf8).write(to: journalURL)
        XCTAssertThrowsError(try journal.allRecordsSnapshot()) { error in
            guard case SpaceGuardError.storageError = error else {
                XCTFail("损坏快照期望抛出 storageError，实际为: \(error)")
                return
            }
        }

        // 4. 无读权限文件 -> fail-closed 抛出 storageError（验证后恢复权限以便清理）
        try Data("[]".utf8).write(to: journalURL)
        XCTAssertEqual(chmod(journalURL.path, 0o000), 0)
        defer { _ = chmod(journalURL.path, 0o600) }
        XCTAssertThrowsError(try journal.allRecordsSnapshot()) { error in
            guard case SpaceGuardError.storageError = error else {
                XCTFail("无权限快照期望抛出 storageError，实际为: \(error)")
                return
            }
        }
    }

    func testUndoPreCancelAndPreAdapterCancelReleaseClaimWithoutInvokingAdapterAndAllowRetry() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/undo-pre-cancel.bin"
        env.fs.putFile(path: filePath, fileID: 960, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let executionResult = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        let trashPath = try XCTUnwrap(executionResult.operation.outcomes.first?.trashPath)
        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let countingAdapter = CountingUndoRestoreAdapter(inner: env.undoAdapter)

        // 场景 A：入口预取消子任务 -> 抛出 CancellationError，不调用适配器且对账日志为空
        let preCancelUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        let preCancelTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await preCancelUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        do {
            _ = try await preCancelTask.value
            XCTFail("预取消任务调用 restore 应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        try await preCancelUndo.close()
        XCTAssertEqual(countingAdapter.restoreCount, 0)
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)
        XCTAssertTrue(env.fs.exists(at: trashPath))
        XCTAssertFalse(env.fs.exists(at: filePath))

        // 场景 B：独占领取 undoInFlight 后在重读权威账本前同步取消当前子任务 -> 安全结清领取且抛出 CancellationError
        let claimCancelUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            afterClaimBeforeReloadHook: {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        )
        let claimCancelTask = Task {
            try await claimCancelUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        do {
            _ = try await claimCancelTask.value
            XCTFail("领取后重读期间取消应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        try await claimCancelUndo.close()
        XCTAssertEqual(countingAdapter.restoreCount, 0)
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)

        // 场景 C：独占领取 undoInFlight 后重读权威账本失败 -> 安全结清领取，不遗留幽灵 undoInFlight
        let reloadFailUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            afterClaimBeforeReloadHook: {
                throw SpaceGuardError.storageError(reason: "模拟重读权威账本异常")
            }
        )
        await assertThrowsStorageError {
            _ = try await reloadFailUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        try await reloadFailUndo.close()
        XCTAssertEqual(countingAdapter.restoreCount, 0)
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)

        // 场景 D：重读权威账本通过后、调用还原适配器前取消当前子任务 -> 安全结清领取且绝不调用适配器
        let preAdapterCancelUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            beforeRestoreAdapterHook: {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        )
        let preAdapterCancelTask = Task {
            try await preAdapterCancelUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        do {
            _ = try await preAdapterCancelTask.value
            XCTFail("调用还原适配器前取消应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        try await preAdapterCancelUndo.close()
        XCTAssertEqual(countingAdapter.restoreCount, 0)
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)

        // 场景 E：正常重试可顺利还原且结清对账记录
        let retryUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        let restoredOutcome = try await retryUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        try await retryUndo.close()
        XCTAssertEqual(restoredOutcome.status, .restored)
        XCTAssertEqual(countingAdapter.restoreCount, 1)
        XCTAssertTrue(env.fs.exists(at: filePath))
        XCTAssertFalse(env.fs.exists(at: trashPath))
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)
    }

    func testUndoCancellationAfterRestoreAdapterRetainsRestoredPendingLedgerFailClosed() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/undo-post-adapter-cancel.bin"
        env.fs.putFile(path: filePath, fileID: 961, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        _ = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))
        let countingAdapter = CountingUndoRestoreAdapter(inner: env.undoAdapter)

        let postAdapterCancelUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: countingAdapter,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            beforeLedgerCommitHook: {
                withUnsafeCurrentTask { $0?.cancel() }
                throw SpaceGuardError.storageError(reason: "模拟还原后取消导致记账中止")
            }
        )

        let cancelAfterRestoreTask = Task {
            try await postAdapterCancelUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        await assertThrowsStorageError {
            _ = try await cancelAfterRestoreTask.value
        }

        XCTAssertEqual(countingAdapter.restoreCount, 1)
        XCTAssertEqual(try journal.records(forOperationID: manifest.id).first?.state, .restoredPendingLedger)
        await assertThrowsStorageError {
            _ = try await postAdapterCancelUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        try await postAdapterCancelUndo.close()
    }

    func testExecutionClaimAfterReloadCancellationAndErrorSettleClaimWithoutCallingTrashAndAllowRetry() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/exec-claim-reload-cancel.bin"
        env.fs.putFile(path: filePath, fileID: 970, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)
        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))

        // 场景 A：claimInFlight 独占领取后重读权威账本抛出 CancellationError -> 安全结清领取，绝不遗留幽灵 inFlight
        let cancelReloadExecutor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            afterClaimBeforeReloadHook: {
                throw CancellationError()
            }
        )
        let cancelTask = Task {
            try await cancelReloadExecutor.execute(manifest: manifest, authorization: auth)
        }
        do {
            _ = try await cancelTask.value
            XCTFail("领取后重读期间取消应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        try await cancelReloadExecutor.close()
        XCTAssertTrue(env.trashAdapter.movedPaths.isEmpty)
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)
        XCTAssertTrue(env.fs.exists(at: filePath))

        // 场景 B：claimInFlight 独占领取后重读权威账本抛出存储异常 -> 安全结清领取，绝不遗留幽灵 inFlight
        let errorReloadExecutor = try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: env.probe,
            trashAdapter: env.trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate },
            afterClaimBeforeReloadHook: {
                throw SpaceGuardError.storageError(reason: "模拟执行前重读权威账本失败")
            }
        )
        await assertThrowsStorageError {
            _ = try await errorReloadExecutor.execute(manifest: manifest, authorization: auth)
        }
        try await errorReloadExecutor.close()
        XCTAssertTrue(env.trashAdapter.movedPaths.isEmpty)
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)
        XCTAssertTrue(env.fs.exists(at: filePath))

        // 场景 C：立即用正常执行器重试 -> 顺利移入废纸篓并结清对账日志
        let retryExecutor = try makeExecutor(env: env, authority: authority)
        let result = try await retryExecutor.execute(manifest: manifest, authorization: auth)
        try await retryExecutor.close()
        XCTAssertEqual(result.operation.status, .completed)
        XCTAssertEqual(env.trashAdapter.movedPaths, [filePath])
        XCTAssertFalse(env.fs.exists(at: filePath))
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)
    }

    func testExecutionCancellationAfterTrashAdapterRetainsMovedPendingLedgerFailClosed() async throws {
        let env = try makeTestEnvironment()
        let filePath = "/Users/alice/Library/Caches/com.example/exec-post-trash-cancel.bin"
        env.fs.putFile(path: filePath, fileID: 971, size: 512, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [filePath], estimatedBytes: [512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)
        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))

        let postTrashCancelExecutor = try DeletionExecutorActor(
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
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw SpaceGuardError.storageError(reason: "模拟移入废纸篓后取消伴随账本失败")
                }
            }
        )

        let task = Task {
            try await postTrashCancelExecutor.execute(manifest: manifest, authorization: auth)
        }
        await assertThrowsStorageError {
            _ = try await task.value
        }

        XCTAssertEqual(env.trashAdapter.movedPaths, [filePath])
        XCTAssertEqual(try journal.records(forOperationID: manifest.id).first?.state, .movedPendingLedger)
        await assertThrowsStorageError {
            _ = try await postTrashCancelExecutor.execute(manifest: manifest, authorization: auth)
        }
        try await postTrashCancelExecutor.close()
    }

    // MARK: - 独立「恢复容器验证」契约与合成测试 (#326)

    func testRestoreContainerValidatorAllowsProtectedParentContainersWhileKeepingTargetProtection() throws {
        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)

        // 1. 不减少目标保护：/Applications 与 ~/Applications 本身仍被 HardcodedDenylist 阻断
        XCTAssertThrowsError(try denylist.validateDeletable(path: "/Applications", isDirectory: true)) { error in
            guard case .denylistBlocked = error as? SpaceGuardError else {
                XCTFail("期望 denylistBlocked，实际为: \(error)")
                return
            }
        }
        XCTAssertThrowsError(try denylist.validateDeletable(path: "/Users/alice/Applications", isDirectory: true)) { error in
            guard case .denylistBlocked = error as? SpaceGuardError else {
                XCTFail("期望 denylistBlocked，实际为: \(error)")
                return
            }
        }

        // 2. 合法目标位于受保护的精确父容器内：/Applications/Demo.app、~/Applications/Demo.app、Containers、~/.codex
        let allowedCases: [(path: String, parent: String, name: String, isDir: Bool, volumeID: UInt64, fileID: UInt64)] = [
            ("/Applications/Demo.app", "/Applications", "Demo.app", true, 10, 1001),
            ("/Users/alice/Applications/Demo.app", "/Users/alice/Applications", "Demo.app", true, 10, 1002),
            ("/Users/alice/Library/Containers/com.example.demo", "/Users/alice/Library/Containers", "com.example.demo", true, 10, 1003),
            ("/Users/alice/.codex/tmp-cache", "/Users/alice/.codex", "tmp-cache", true, 10, 1004)
        ]

        for entry in allowedCases {
            let item = OperationManifestItem(
                identity: FileIdentity(volumeID: entry.volumeID, fileID: entry.fileID),
                canonicalPath: entry.path,
                fileType: entry.isDir ? .directory : .regularFile,
                logicalBytes: 4096,
                modifiedAt: Self.baseDate,
                riskLevel: .r1
            )
            let observation = RestoreContainerObservation(
                destinationAvailability: .absent,
                parentExists: true,
                parentFileType: .directory,
                resolvedParentPath: entry.parent,
                parentIdentity: FileIdentity(volumeID: entry.volumeID, fileID: 99),
                parentIsWritable: true
            )
            let verified = try RestoreContainerValidator.validate(
                manifestItem: item,
                trashPath: "/Users/alice/.Trash/\(entry.name)",
                observation: observation,
                denylist: denylist
            )
            XCTAssertEqual(verified.originalPath, entry.path)
            XCTAssertEqual(verified.originalParentPath, entry.parent)
            XCTAssertEqual(verified.resolvedParentPath, entry.parent)
            XCTAssertEqual(verified.originalEntryName, entry.name)
            XCTAssertEqual(verified.resolvedTargetPath, entry.path)
            XCTAssertEqual(verified.parentIdentity, FileIdentity(volumeID: entry.volumeID, fileID: 99))
            XCTAssertEqual(verified.expectedVolumeID, entry.volumeID)
        }

        // 3. macOS 系统前缀合法单向映射：/var/... -> /private/var/...
        let varItem = OperationManifestItem(
            identity: FileIdentity(volumeID: 10, fileID: 2001),
            canonicalPath: "/var/folders/ab/demo.bin",
            fileType: .regularFile,
            logicalBytes: 128,
            modifiedAt: Self.baseDate,
            riskLevel: .r1
        )
        let varObservation = RestoreContainerObservation(
            destinationAvailability: .absent,
            parentExists: true,
            parentFileType: .directory,
            resolvedParentPath: "/private/var/folders/ab",
            parentIdentity: FileIdentity(volumeID: 10, fileID: 2000),
            parentIsWritable: true
        )
        let varVerified = try RestoreContainerValidator.validate(
            manifestItem: varItem,
            trashPath: "/Users/alice/.Trash/demo.bin",
            observation: varObservation,
            denylist: denylist
        )
        XCTAssertEqual(varVerified.resolvedParentPath, "/private/var/folders/ab")
        XCTAssertEqual(varVerified.resolvedTargetPath, "/private/var/folders/ab/demo.bin")
    }

    func testRestoreContainerValidatorRejectsProtectedTargetsInvalidPathsAndUntrustedContainers() throws {
        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)

        // 1. 原目标本身受保护：全部阻断为 denylistBlocked
        let blockedTargets: [(String, FileEntryType)] = [
            ("/Applications", .directory),
            ("/Users/alice/Applications", .directory),
            ("/System/Applications/Safari.app", .directory),
            ("/Users/alice/.ssh/id_rsa", .regularFile),
            ("/Users/alice/Library/Keychains/login.keychain-db", .regularFile),
            ("/Users/alice/.codex/auth.json", .regularFile),
            ("/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/Message/msg.db", .regularFile),
            ("/RootItem.app", .directory)
        ]
        for (path, fileType) in blockedTargets {
            let item = OperationManifestItem(
                identity: FileIdentity(volumeID: 1, fileID: 10),
                canonicalPath: path,
                fileType: fileType,
                logicalBytes: 16,
                modifiedAt: Self.baseDate,
                riskLevel: .r1
            )
            XCTAssertThrowsError(try RestoreContainerValidator.parseAndValidateTarget(manifestItem: item, denylist: denylist)) { error in
                guard case .denylistBlocked = error as? SpaceGuardError else {
                    XCTFail("目标 \(path) 期望 denylistBlocked，实际为: \(error)")
                    return
                }
            }
        }

        // 2. 非规范化路径 / 非法原名：全部拒绝为 invalidPath
        let invalidPaths = [
            "/Applications/Demo.app/",
            "/Applications/./Demo.app",
            "/Applications/../Applications/Demo.app",
            "/Applications//Demo.app",
            "~/Applications/Demo.app",
            "Applications/Demo.app",
            "/Applications/Demo\0.app"
        ]
        for path in invalidPaths {
            let item = OperationManifestItem(
                identity: FileIdentity(volumeID: 1, fileID: 10),
                canonicalPath: path,
                fileType: .directory,
                logicalBytes: 16,
                modifiedAt: Self.baseDate,
                riskLevel: .r1
            )
            XCTAssertThrowsError(try RestoreContainerValidator.parseAndValidateTarget(manifestItem: item, denylist: denylist)) { error in
                guard case .invalidPath = error as? SpaceGuardError else {
                    XCTFail("路径 \(path) 期望 invalidPath，实际为: \(error)")
                    return
                }
            }
        }

        // 3. 原清单身份未确认（volumeID == 0 或 fileID == 0）
        for badIdentity in [FileIdentity(volumeID: 0, fileID: 10), FileIdentity(volumeID: 1, fileID: 0)] {
            let item = OperationManifestItem(
                identity: badIdentity,
                canonicalPath: "/Applications/Demo.app",
                fileType: .directory,
                logicalBytes: 16,
                modifiedAt: Self.baseDate,
                riskLevel: .r1
            )
            XCTAssertThrowsError(try RestoreContainerValidator.parseAndValidateTarget(manifestItem: item, denylist: denylist)) { error in
                guard case .toctouMismatch = error as? SpaceGuardError else {
                    XCTFail("未确认身份 \(badIdentity) 期望 toctouMismatch，实际为: \(error)")
                    return
                }
            }
        }

        // 4. 容器观测异常矩阵
        let validItem = OperationManifestItem(
            identity: FileIdentity(volumeID: 10, fileID: 500),
            canonicalPath: "/Applications/Demo.app",
            fileType: .directory,
            logicalBytes: 1024,
            modifiedAt: Self.baseDate,
            riskLevel: .r1
        )
        let trashPath = "/Users/alice/.Trash/Demo.app"

        let conflictObservations: [RestoreContainerObservation] = [
            // 目标已存在
            RestoreContainerObservation(destinationAvailability: .occupied, parentExists: true, parentFileType: .directory, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 10, fileID: 1), parentIsWritable: true),
            // 目标占用状态不明
            RestoreContainerObservation(destinationAvailability: .indeterminate(errnoCode: EACCES), parentExists: true, parentFileType: .directory, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 10, fileID: 1), parentIsWritable: true),
            // 父目录不存在
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: false, parentFileType: nil, resolvedParentPath: nil, parentIdentity: nil, parentIsWritable: false),
            // 父目录为符号链接
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .symbolicLink, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 10, fileID: 1), parentIsWritable: true),
            // 父目录为普通文件
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .regularFile, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 10, fileID: 1), parentIsWritable: true),
            // 父目录类型未知
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: nil, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 10, fileID: 1), parentIsWritable: true),
            // 真实父路径解析失败
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .directory, resolvedParentPath: nil, parentIdentity: FileIdentity(volumeID: 10, fileID: 1), parentIsWritable: true),
            // 父目录身份缺失 / 未确认
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .directory, resolvedParentPath: "/Applications", parentIdentity: nil, parentIsWritable: true),
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .directory, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 0, fileID: 1), parentIsWritable: true),
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .directory, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 10, fileID: 0), parentIsWritable: true),
            // 父目录不同卷
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .directory, resolvedParentPath: "/Applications", parentIdentity: FileIdentity(volumeID: 99, fileID: 1), parentIsWritable: true),
            // 祖先符号链接重定向至无关目录
            RestoreContainerObservation(destinationAvailability: .absent, parentExists: true, parentFileType: .directory, resolvedParentPath: "/Users/alice/Other/Sub", parentIdentity: FileIdentity(volumeID: 10, fileID: 1), parentIsWritable: true)
        ]

        for obs in conflictObservations {
            XCTAssertThrowsError(try RestoreContainerValidator.validate(manifestItem: validItem, trashPath: trashPath, observation: obs, denylist: denylist)) { error in
                guard case .restoreConflict = error as? SpaceGuardError else {
                    XCTFail("观测 \(obs) 期望 restoreConflict，实际为: \(error)")
                    return
                }
            }
        }

        // 5. 父目录被重定向至 Denylist 敏感子树：必须抛出 denylistBlocked
        for sensitiveParent in ["/System/Library", "/Users/alice/.ssh"] {
            let obs = RestoreContainerObservation(
                destinationAvailability: .absent,
                parentExists: true,
                parentFileType: .directory,
                resolvedParentPath: sensitiveParent,
                parentIdentity: FileIdentity(volumeID: 10, fileID: 1),
                parentIsWritable: true
            )
            XCTAssertThrowsError(try RestoreContainerValidator.validate(manifestItem: validItem, trashPath: trashPath, observation: obs, denylist: denylist)) { error in
                guard case .denylistBlocked = error as? SpaceGuardError else {
                    XCTFail("敏感重定向 \(sensitiveParent) 期望 denylistBlocked，实际为: \(error)")
                    return
                }
            }
        }

        // 6. 父目录不可写：必须抛出 permissionDenied
        let readOnlyObs = RestoreContainerObservation(
            destinationAvailability: .absent,
            parentExists: true,
            parentFileType: .directory,
            resolvedParentPath: "/Applications",
            parentIdentity: FileIdentity(volumeID: 10, fileID: 1),
            parentIsWritable: false,
            parentAccessErrno: EACCES
        )
        XCTAssertThrowsError(try RestoreContainerValidator.validate(manifestItem: validItem, trashPath: trashPath, observation: readOnlyObs, denylist: denylist)) { error in
            guard case .permissionDenied = error as? SpaceGuardError else {
                XCTFail("不可写父容器期望 permissionDenied，实际为: \(error)")
                return
            }
        }
    }

    func testUndoExecutorAllowsAppRestoreUnderApplicationsWhileRejectingDisabledAndBadContainers() async throws {
        let env = try makeTestEnvironment()
        let systemApp = "/Applications/Demo.app"
        let userApp = "/Users/alice/Applications/Demo.app"
        env.fs.putFile(path: systemApp, volumeID: 10, fileID: 7001, fileType: .directory, size: 4096, modifiedAt: Self.baseDate)
        env.fs.putFile(path: userApp, volumeID: 10, fileID: 7002, fileType: .directory, size: 4096, modifiedAt: Self.baseDate)

        let manifest = try buildManifest(from: env.fs, paths: [systemApp, userApp], estimatedBytes: [4096, 4096])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let executed = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()
        XCTAssertEqual(executed.operation.status, .completed)

        let journal = ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL))

        // 1. 仅实现旧方法的自定义 UndoDestinationChecking 必须走 Fail-Closed 默认实现，不调用适配器且不残留未决对账
        let legacyCounter = CountingUndoRestoreAdapter(inner: env.undoAdapter)
        let legacyUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            restoreAdapter: legacyCounter,
            probe: env.probe,
            destinationChecker: LegacyOnlyDestinationChecker(),
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        do {
            _ = try await legacyUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
            XCTFail("未覆写 observeRestoreContainer 的校验器必须 Fail-Closed 拒绝")
        } catch let error as SpaceGuardError {
            guard case .restoreConflict = error else {
                XCTFail("期望 restoreConflict，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(legacyCounter.restoreCount, 0)
        XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty)
        try await legacyUndo.close()

        // 2. 负向容器矩阵：目标已占用 / 父目录消失 / 父目录变软链 / 父目录换卷 / 父目录身份缺失
        let badContainers: [(String, () -> Void)] = [
            ("目标已占用", { env.fs.setDestinationAvailabilityOverride(path: systemApp, availability: .occupied) }),
            ("父目录消失", { env.fs.removeContainer(at: "/Applications") }),
            ("父目录变软链", { env.fs.setContainer(path: "/Applications", fileType: .symbolicLink, resolvedPath: "/Applications", identity: FileIdentity(volumeID: 10, fileID: 99), isWritable: true) }),
            ("父目录换卷", { env.fs.setContainer(path: "/Applications", fileType: .directory, resolvedPath: "/Applications", identity: FileIdentity(volumeID: 77, fileID: 99), isWritable: true) }),
            ("父目录身份缺失", { env.fs.setContainer(path: "/Applications", fileType: .directory, resolvedPath: "/Applications", identity: nil, isWritable: true) })
        ]
        for (label, mutate) in badContainers {
            env.fs.setDestinationAvailabilityOverride(path: systemApp, availability: nil)
            env.fs.setContainer(path: "/Applications", fileType: .directory, resolvedPath: "/Applications", identity: FileIdentity(volumeID: 10, fileID: 99), isWritable: true)
            mutate()

            let counter = CountingUndoRestoreAdapter(inner: env.undoAdapter)
            let guardedUndo = try UndoExecutorActor(
                databaseURL: env.databaseURL,
                restoreAdapter: counter,
                probe: env.probe,
                destinationChecker: env.destinationChecker,
                reconciliationJournal: journal,
                denylist: env.denylist,
                clock: { Self.baseDate }
            )
            do {
                _ = try await guardedUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
                XCTFail("\(label) 必须被拒绝")
            } catch let error as SpaceGuardError {
                guard case .restoreConflict = error else {
                    XCTFail("\(label) 期望 restoreConflict，实际为: \(error)")
                    return
                }
            }
            XCTAssertEqual(counter.restoreCount, 0, "\(label) 不应调用 restoreAdapter")
            XCTAssertTrue(try journal.records(forOperationID: manifest.id).isEmpty, "\(label) 不应残留未决对账")
            try await guardedUndo.close()
        }

        // 恢复合法容器状态
        env.fs.setDestinationAvailabilityOverride(path: systemApp, availability: nil)
        env.fs.setContainer(path: "/Applications", fileType: .directory, resolvedPath: "/Applications", identity: FileIdentity(volumeID: 10, fileID: 99), isWritable: true)

        // 3. 合法容器下默认构造仍为 DisabledUndoRestoreAdapter，绝不启用生产适配器
        let disabledUndo = try UndoExecutorActor(
            databaseURL: env.databaseURL,
            probe: env.probe,
            destinationChecker: env.destinationChecker,
            reconciliationJournal: journal,
            denylist: env.denylist,
            clock: { Self.baseDate }
        )
        await assertThrowsStorageError {
            _ = try await disabledUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        }
        XCTAssertEqual(try journal.records(forOperationID: manifest.id).first?.state, .unresolvedUndo)
        try await disabledUndo.close()
        try journal.settle(operationID: manifest.id, itemID: manifest.items[0].id)

        // 4. 合法注入恢复适配器时，/Applications/Demo.app 与 ~/Applications/Demo.app 均可完成合成撤销
        let enabledUndo = try makeUndoExecutor(env: env)
        let r1 = try await enabledUndo.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        let r2 = try await enabledUndo.restore(operationID: manifest.id, itemID: manifest.items[1].id)
        try await enabledUndo.close()

        XCTAssertEqual(r1.status, .restored)
        XCTAssertEqual(r2.status, .restored)
        XCTAssertTrue(env.fs.exists(at: systemApp))
        XCTAssertTrue(env.fs.exists(at: userApp))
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

    private struct RealDiskEnvironment {
        let databaseURL: URL
        let workDir: URL
        let trashDir: URL
        let trashAdapter: IsolatedDirectoryTrashAdapter
        let undoAdapter: IsolatedDirectoryUndoRestoreAdapter
        let denylist: HardcodedDenylist
    }

    private func makeRealDiskEnvironment() throws -> RealDiskEnvironment {
        guard let root = tempRootURL else {
            throw SpaceGuardError.storageError(reason: "临时测试根目录未初始化")
        }
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let trashDir = root.appendingPathComponent("isolated-trash", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)
        return RealDiskEnvironment(
            databaseURL: root.appendingPathComponent("real-ledger.sqlite"),
            workDir: workDir,
            trashDir: trashDir,
            trashAdapter: IsolatedDirectoryTrashAdapter.real(workingRoot: workDir, trashRoot: trashDir),
            undoAdapter: IsolatedDirectoryUndoRestoreAdapter.real(workingRoot: workDir, trashRoot: trashDir),
            denylist: denylist
        )
    }

    private func buildManifestFromRealDisk(
        paths: [String],
        estimatedBytes: [Int64?],
        denylist: HardcodedDenylist
    ) throws -> OperationManifest {
        let probe = PosixReadOnlyTargetProbe()
        var candidates: [DeletionCandidate] = []
        for (idx, path) in paths.enumerated() {
            var statBuf = stat()
            guard lstat(path, &statBuf) == 0 else {
                throw SpaceGuardError.systemCallFailed(operation: "lstat", path: path, errnoCode: errno)
            }
            let fileType: FileEntryType = switch statBuf.st_mode & S_IFMT {
            case S_IFREG: .regularFile
            case S_IFDIR: .directory
            case S_IFLNK: .symbolicLink
            default: .unknown
            }
            let mtime = Date(
                timeIntervalSince1970: TimeInterval(statBuf.st_mtimespec.tv_sec)
                    + TimeInterval(statBuf.st_mtimespec.tv_nsec) / 1_000_000_000.0
            )
            let seedItem = OperationManifestItem(
                identity: FileIdentity(
                    volumeID: UInt64(UInt32(bitPattern: statBuf.st_dev)),
                    fileID: UInt64(statBuf.st_ino)
                ),
                canonicalPath: path,
                fileType: fileType,
                logicalBytes: Int64(statBuf.st_size),
                modifiedAt: mtime,
                riskLevel: .r1
            )
            let observation = try probe.probe(item: seedItem)
            candidates.append(
                DeletionCandidate(
                    identity: seedItem.identity,
                    canonicalPath: path,
                    resolvedPath: observation?.targetSnapshot.resolvedPath,
                    fileType: fileType,
                    logicalBytes: seedItem.logicalBytes,
                    estimatedReclaimableBytes: estimatedBytes[idx],
                    modifiedAt: observation?.observedModifiedAt ?? mtime,
                    riskLevel: .r1,
                    isSelected: true
                )
            )
        }
        return try ManifestBuilder.build(
            from: candidates,
            operationType: .cleanup,
            denylist: denylist,
            createdAt: Self.baseDate
        )
    }

    private func issueR1Authorization(
        authority: AuthorizationAuthority,
        manifest: OperationManifest,
        denylist: HardcodedDenylist = HardcodedDenylist(homeDirectory: ExecutionTests.testHome)
    ) async throws -> DeletionAuthorization {
        let confirmation = RiskConfirmation(manifest: manifest, isR1Confirmed: true, confirmedAt: Self.baseDate)
        return try await authority.issue(
            manifest: manifest,
            confirmation: confirmation,
            now: Self.baseDate,
            denylist: denylist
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

    struct Container {
        let fileType: FileEntryType?
        let resolvedPath: String?
        let identity: FileIdentity?
        let isWritable: Bool
        let accessErrno: Int32?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var containers: [String: Container] = [:]
    private var destinationAvailabilityOverrides: [String: RestoreDestinationAvailability] = [:]
    private var nextSyntheticParentFileID: UInt64 = 900_000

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
            let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
            if containers[parentPath] == nil {
                let parentFileID = nextSyntheticParentFileID
                nextSyntheticParentFileID += 1
                containers[parentPath] = Container(
                    fileType: .directory,
                    resolvedPath: parentPath,
                    identity: FileIdentity(volumeID: volumeID, fileID: parentFileID),
                    isWritable: true,
                    accessErrno: nil
                )
            }
        }
    }

    func setContainer(
        path: String,
        fileType: FileEntryType?,
        resolvedPath: String?,
        identity: FileIdentity?,
        isWritable: Bool,
        accessErrno: Int32? = nil
    ) {
        lock.withLock {
            containers[path] = Container(
                fileType: fileType,
                resolvedPath: resolvedPath,
                identity: identity,
                isWritable: isWritable,
                accessErrno: accessErrno
            )
        }
    }

    func removeContainer(at path: String) {
        lock.withLock {
            _ = containers.removeValue(forKey: path)
        }
    }

    func setDestinationAvailabilityOverride(path: String, availability: RestoreDestinationAvailability?) {
        lock.withLock {
            if let availability {
                destinationAvailabilityOverrides[path] = availability
            } else {
                destinationAvailabilityOverrides.removeValue(forKey: path)
            }
        }
    }

    func observeContainer(for originalPath: String) -> RestoreContainerObservation {
        lock.withLock {
            let availability: RestoreDestinationAvailability = destinationAvailabilityOverrides[originalPath]
                ?? (entries[originalPath] != nil ? .occupied : .absent)
            guard let split = RestoreContainerValidator.splitCanonicalPath(originalPath),
                  let container = containers[split.parentPath] else {
                return RestoreContainerObservation(
                    destinationAvailability: availability,
                    parentExists: false,
                    parentFileType: nil,
                    resolvedParentPath: nil,
                    parentIdentity: nil,
                    parentIsWritable: false
                )
            }
            return RestoreContainerObservation(
                destinationAvailability: availability,
                parentExists: true,
                parentFileType: container.fileType,
                resolvedParentPath: container.resolvedPath,
                parentIdentity: container.identity,
                parentIsWritable: container.isWritable,
                parentAccessErrno: container.accessErrno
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

    func observeRestoreContainer(originalPath: String, trashPath: String) throws -> RestoreContainerObservation {
        fs.observeContainer(for: originalPath)
    }
}

/// 仅实现旧方法的测试替身，用于验证 `observeRestoreContainer` 默认实现严格 Fail-Closed。
private struct LegacyOnlyDestinationChecker: UndoDestinationChecking {
    func validateDestinationSafeForRestore(originalPath: String, trashPath: String) throws {}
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

/// 隔离边界校验模式：显式区分纯词法替身与真实文件系统路径解析。
private enum BoundaryVerificationMode: Sendable {
    /// 纯词法替身模式：全程（含 init 与每次校验）不做任何磁盘 I/O 或路径解析
    case lexicalStubOnly
    /// 真实文件系统校验模式：使用注入解析器解析夹具根与父目录；任一解析失败立即 Fail-Closed 拒绝
    case realFilesystem(resolver: @Sendable (String) -> String?)

    static var systemRealFilesystem: BoundaryVerificationMode {
        .realFilesystem { path in
            guard let cResolved = realpath(path, nil) else {
                return nil
            }
            defer { free(cResolved) }
            return String(cString: cResolved)
        }
    }
}

/// 隔离临时目录边界校验器：
/// - `.lexicalStubOnly` 模式下全程零磁盘 I/O（含 init）；
/// - `.realFilesystem` 模式下在每次校验时解析夹具根与直接父目录，任一解析失败均立即 Fail-Closed 拒绝，绝不退化为仅词法校验。
private struct IsolatedBoundaryValidator: Sendable {
    private let lexicalWorkingRoot: String
    private let lexicalTrashRoot: String
    private let mode: BoundaryVerificationMode

    init(workingRoot: URL, trashRoot: URL, mode: BoundaryVerificationMode) {
        self.lexicalWorkingRoot = Self.normalizeLexicalPath(workingRoot.path) ?? workingRoot.path
        self.lexicalTrashRoot = Self.normalizeLexicalPath(trashRoot.path) ?? trashRoot.path
        self.mode = mode
    }

    func validateInWorkingRoot(_ rawPath: String) throws {
        try validateDescendant(rawPath, lexicalRoot: lexicalWorkingRoot, label: "工作根")
    }

    func validateInTrashRoot(_ rawPath: String) throws {
        try validateDescendant(rawPath, lexicalRoot: lexicalTrashRoot, label: "隔离回收根")
    }

    private func validateDescendant(
        _ rawPath: String,
        lexicalRoot: String,
        label: String
    ) throws {
        // 1. 纯词法格式检查（无任何磁盘 I/O）：拒绝空路径、\0、相对路径、含 ./.. 组件
        guard let normalized = Self.normalizeLexicalPath(rawPath) else {
            throw SpaceGuardError.invalidPath(
                path: rawPath,
                reason: "路径非法或包含相对跳转组件，拒绝访问\(label)外部"
            )
        }

        let resolvedRoot: String?
        let allowedRoots: [String]
        switch mode {
        case .lexicalStubOnly:
            resolvedRoot = nil
            allowedRoots = [lexicalRoot]
        case let .realFilesystem(resolver):
            guard let resolved = resolver(lexicalRoot) else {
                throw SpaceGuardError.invalidPath(
                    path: rawPath,
                    reason: "无法解析独占\(label)真实路径（\(lexicalRoot)），拒绝退化为仅词法校验"
                )
            }
            resolvedRoot = resolved
            allowedRoots = (resolved == lexicalRoot) ? [lexicalRoot] : [lexicalRoot, resolved]
        }

        let pathComponents = normalized.split(separator: "/", omittingEmptySubsequences: true)
        let isStrictDescendant = allowedRoots.contains { root in
            let rootComponents = root.split(separator: "/", omittingEmptySubsequences: true)
            return pathComponents.count > rootComponents.count
                && Array(pathComponents.prefix(rootComponents.count)) == rootComponents
        }
        guard isStrictDescendant else {
            throw SpaceGuardError.invalidPath(
                path: rawPath,
                reason: "路径不在独占\(label)边界内或为根目录自身，拒绝执行移动"
            )
        }

        // 2. 真实模式下确认词法归属后，必须通过解析器验证直接父目录真实归属
        if case let .realFilesystem(resolver) = mode, let resolvedRoot {
            let parentPath = URL(fileURLWithPath: normalized).deletingLastPathComponent().path
            guard let realParent = resolver(parentPath) else {
                throw SpaceGuardError.invalidPath(
                    path: rawPath,
                    reason: "无法确认父目录真实归属，拒绝执行移动"
                )
            }
            guard realParent == resolvedRoot || realParent.hasPrefix(resolvedRoot + "/") else {
                throw SpaceGuardError.invalidPath(
                    path: rawPath,
                    reason: "父目录真实解析路径越出独占\(label)边界（\(realParent)），拒绝执行移动"
                )
            }
        }
    }

    private static func normalizeLexicalPath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty, !rawPath.utf8.contains(0), rawPath.hasPrefix("/") else {
            return nil
        }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !segments.isEmpty else { return nil }
        for segment in segments where segment == "." || segment == ".." {
            return nil
        }
        return "/" + segments.joined(separator: "/")
    }
}

private final class MoveCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [(source: String, destination: String)] = []

    var count: Int {
        lock.withLock { records.count }
    }

    func record(source: String, destination: String) {
        lock.withLock { records.append((source, destination)) }
    }
}

/// 隔离临时目录模拟废纸篓适配器（严格绑定独占工作根与回收根，严禁触碰系统 `~/.Trash` 或执行永久删除）。
private final class IsolatedDirectoryTrashAdapter: TrashAdapting, @unchecked Sendable {
    private let lock = NSLock()
    private let trashRoot: URL
    private let validator: IsolatedBoundaryValidator
    private let moveHandler: @Sendable (String, String) throws -> Void
    private var destinations: [String] = []

    private init(
        workingRoot: URL,
        trashRoot: URL,
        verificationMode: BoundaryVerificationMode,
        moveHandler: @escaping @Sendable (String, String) throws -> Void
    ) {
        self.trashRoot = trashRoot
        self.validator = IsolatedBoundaryValidator(
            workingRoot: workingRoot,
            trashRoot: trashRoot,
            mode: verificationMode
        )
        self.moveHandler = moveHandler
    }

    /// 替身构造：强制固定 `.lexicalStubOnly`，`moveHandler` 必填，彻底杜绝落到 `FileManager` 磁盘 I/O。
    static func stub(
        workingRoot: URL,
        trashRoot: URL,
        moveHandler: @escaping @Sendable (String, String) throws -> Void
    ) -> IsolatedDirectoryTrashAdapter {
        IsolatedDirectoryTrashAdapter(
            workingRoot: workingRoot,
            trashRoot: trashRoot,
            verificationMode: .lexicalStubOnly,
            moveHandler: moveHandler
        )
    }

    /// 真实夹具构造：强制固定 `.realFilesystem`，默认使用系统 `realpath` 与 `FileManager.default.moveItem`。
    static func real(
        workingRoot: URL,
        trashRoot: URL,
        resolver: (@Sendable (String) -> String?)? = nil,
        moveHandler: @escaping @Sendable (String, String) throws -> Void = { src, dst in
            try FileManager.default.moveItem(atPath: src, toPath: dst)
        }
    ) -> IsolatedDirectoryTrashAdapter {
        let mode: BoundaryVerificationMode = resolver.map { .realFilesystem(resolver: $0) }
            ?? .systemRealFilesystem
        return IsolatedDirectoryTrashAdapter(
            workingRoot: workingRoot,
            trashRoot: trashRoot,
            verificationMode: mode,
            moveHandler: moveHandler
        )
    }

    var movedDestinations: [String] {
        lock.withLock { destinations }
    }

    func moveToTrash(at verifiedPath: String) throws -> String {
        try validator.validateInWorkingRoot(verifiedPath)
        let name = URL(fileURLWithPath: verifiedPath).lastPathComponent
        let destURL = trashRoot.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try validator.validateInTrashRoot(destURL.path)
        try moveHandler(verifiedPath, destURL.path)
        lock.withLock { destinations.append(destURL.path) }
        return destURL.path
    }
}

/// 隔离临时目录不覆盖还原适配器（严格绑定回收根与独占工作根，并在真实模式下核验目标不存在）。
private struct IsolatedDirectoryUndoRestoreAdapter: UndoRestoreAdapting {
    private let validator: IsolatedBoundaryValidator
    private let isRealFilesystemMode: Bool
    private let moveHandler: @Sendable (String, String) throws -> Void

    private init(
        workingRoot: URL,
        trashRoot: URL,
        verificationMode: BoundaryVerificationMode,
        moveHandler: @escaping @Sendable (String, String) throws -> Void
    ) {
        self.validator = IsolatedBoundaryValidator(
            workingRoot: workingRoot,
            trashRoot: trashRoot,
            mode: verificationMode
        )
        if case .realFilesystem = verificationMode {
            self.isRealFilesystemMode = true
        } else {
            self.isRealFilesystemMode = false
        }
        self.moveHandler = moveHandler
    }

    /// 替身构造：强制固定 `.lexicalStubOnly`，`moveHandler` 必填，彻底杜绝落到 `FileManager` 或 `lstat`。
    static func stub(
        workingRoot: URL,
        trashRoot: URL,
        moveHandler: @escaping @Sendable (String, String) throws -> Void
    ) -> IsolatedDirectoryUndoRestoreAdapter {
        IsolatedDirectoryUndoRestoreAdapter(
            workingRoot: workingRoot,
            trashRoot: trashRoot,
            verificationMode: .lexicalStubOnly,
            moveHandler: moveHandler
        )
    }

    /// 真实夹具构造：强制固定 `.realFilesystem`，默认使用系统 `realpath` 与 `FileManager.default.moveItem`。
    static func real(
        workingRoot: URL,
        trashRoot: URL,
        resolver: (@Sendable (String) -> String?)? = nil,
        moveHandler: @escaping @Sendable (String, String) throws -> Void = { src, dst in
            try FileManager.default.moveItem(atPath: src, toPath: dst)
        }
    ) -> IsolatedDirectoryUndoRestoreAdapter {
        let mode: BoundaryVerificationMode = resolver.map { .realFilesystem(resolver: $0) }
            ?? .systemRealFilesystem
        return IsolatedDirectoryUndoRestoreAdapter(
            workingRoot: workingRoot,
            trashRoot: trashRoot,
            verificationMode: mode,
            moveHandler: moveHandler
        )
    }

    func restoreItem(from trashPath: String, to originalPath: String) throws {
        try validator.validateInTrashRoot(trashPath)
        try validator.validateInWorkingRoot(originalPath)

        if isRealFilesystemMode {
            var st = stat()
            errno = 0
            if lstat(originalPath, &st) == 0 || errno != ENOENT {
                throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
            }
        }
        try moveHandler(trashPath, originalPath)
    }
}

/// 记录收到的清单条目并安全拒绝搬移的注入替身（用于验证源身份未证明时绝不记为成功）。
private final class RecordingRefusingTrashAdapter: TrashAdapting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(item: OperationManifestItem, resolvedPath: String)] = []

    var calls: [(item: OperationManifestItem, resolvedPath: String)] {
        lock.withLock { recorded }
    }

    func moveToTrash(at verifiedPath: String) throws -> String {
        throw SpaceGuardError.systemCallFailed(
            operation: "moveToTrash(unverified-source-identity)",
            path: verifiedPath,
            errnoCode: ENOTSUP
        )
    }

    func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        lock.withLock { recorded.append((verifiedItem, resolvedPath)) }
        throw SpaceGuardError.systemCallFailed(
            operation: "moveToTrash(unverified-source-identity)",
            path: resolvedPath,
            errnoCode: ENOTSUP
        )
    }
}

/// 记录收到的清单条目并安全拒绝还原的注入替身（用于验证源身份未证明时绝不记为已还原）。
private final class RecordingRefusingUndoRestoreAdapter: UndoRestoreAdapting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(item: OperationManifestItem, trashPath: String, originalPath: String)] = []

    var calls: [(item: OperationManifestItem, trashPath: String, originalPath: String)] {
        lock.withLock { recorded }
    }

    func restoreItem(from trashPath: String, to originalPath: String) throws {
        throw SpaceGuardError.systemCallFailed(
            operation: "restoreItem(unverified-source-identity)",
            path: originalPath,
            errnoCode: ENOTSUP
        )
    }

    func restoreItem(verifiedItem: OperationManifestItem, from trashPath: String, to originalPath: String) throws {
        lock.withLock { recorded.append((verifiedItem, trashPath, originalPath)) }
        throw SpaceGuardError.systemCallFailed(
            operation: "restoreItem(unverified-source-identity)",
            path: originalPath,
            errnoCode: ENOTSUP
        )
    }
}

/// 线程安全磁盘快照读取次数计数器（用于验证单次全量快照避免 N+1 解析）。
private final class DiskLoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var rawCount = 0

    var count: Int {
        lock.withLock { rawCount }
    }

    func increment() {
        lock.withLock { rawCount += 1 }
    }

    func reset() {
        lock.withLock { rawCount = 0 }
    }
}
