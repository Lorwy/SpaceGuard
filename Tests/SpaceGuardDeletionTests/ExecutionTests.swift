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

    // MARK: - 5. #96 显式作用域 POSIX 句柄绑定废纸篓与内核级不覆盖撤销临时目录集成测试

    func testPosixScopedTrashAndNoOverwriteUndoEndToEndInTempDirectory() async throws {
        let rawRoot = try XCTUnwrap(tempRootURL)
        let rootPath = try XCTUnwrap(realpathString(rawRoot.path))
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let sourceRoot = rootURL.appendingPathComponent("source", isDirectory: true)
        let trashRoot = rootURL.appendingPathComponent("trash", isDirectory: true)
        let parkingRoot = rootURL.appendingPathComponent("parking", isDirectory: true)
        let nestedDir = sourceRoot.appendingPathComponent("nested-dir", isDirectory: true)
        let dbURL = rootURL.appendingPathComponent("posix-scoped-ledger.sqlite")

        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: parkingRoot, withIntermediateDirectories: true)

        let regularFileURL = sourceRoot.appendingPathComponent("payload.txt")
        let innerFileURL = nestedDir.appendingPathComponent("inner.bin")
        let symlinkTargetURL = rootURL.appendingPathComponent("sym-target.txt")
        let symlinkURL = sourceRoot.appendingPathComponent("valid.link")

        let fileData = Data("spaceguard-posix-scoped-payload".utf8)
        try fileData.write(to: regularFileURL)
        try Data("inner-dir-data".utf8).write(to: innerFileURL)
        try Data("target-preserved".utf8).write(to: symlinkTargetURL)
        try FileManager.default.createSymbolicLink(
            atPath: symlinkURL.path,
            withDestinationPath: symlinkTargetURL.path
        )

        let initialRegularID = try fileIdentity(at: regularFileURL.path)
        let initialDirID = try fileIdentity(at: nestedDir.path)
        let initialSymlinkID = try fileIdentity(at: symlinkURL.path)

        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)
        let trashAdapter = try PosixScopedTrashAdapter(
            allowedSourceRoot: sourceRoot,
            trashRoot: trashRoot,
            denylist: denylist
        )
        let restoreAdapter = try PosixNoOverwriteUndoRestoreAdapter(
            trashRoot: trashRoot,
            allowedRestoreRoot: sourceRoot,
            denylist: denylist
        )

        // 旧入口（无 OperationManifestItem 源身份）必须 fail-closed 拒绝
        XCTAssertThrowsError(try trashAdapter.moveToTrash(at: regularFileURL.path)) { error in
            guard case let .systemCallFailed(_, _, errnoCode) = error as? SpaceGuardError else {
                XCTFail("期望 systemCallFailed，实际: \(error)")
                return
            }
            XCTAssertEqual(errnoCode, ENOTSUP)
        }
        XCTAssertThrowsError(try restoreAdapter.restoreItem(from: trashRoot.path, to: regularFileURL.path)) { error in
            guard case let .systemCallFailed(_, _, errnoCode) = error as? SpaceGuardError else {
                XCTFail("期望 systemCallFailed，实际: \(error)")
                return
            }
            XCTAssertEqual(errnoCode, ENOTSUP)
        }

        let probe = PosixReadOnlyTargetProbe()
        let manifest = try buildManifestFromRealDisk(
            paths: [regularFileURL.path, nestedDir.path, symlinkURL.path],
            estimatedBytes: [Int64(fileData.count), nil, nil],
            denylist: denylist
        )
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest, denylist: denylist)

        let executor = try DeletionExecutorActor(
            databaseURL: dbURL,
            authority: authority,
            preflightVerifier: PreflightVerifier(clock: { Self.baseDate }),
            probe: probe,
            trashAdapter: trashAdapter,
            capacityMeasurer: UnavailableCapacityMeasurer(),
            denylist: denylist,
            clock: { Self.baseDate }
        )
        let result = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        XCTAssertEqual(result.operation.status, .completed)
        XCTAssertTrue(result.pendingReconciliationRecords.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: regularFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedDir.path))
        XCTAssertNil(lstatIdentity(at: symlinkURL.path))

        let regularOutcome = try XCTUnwrap(result.operation.outcomes.first(where: { $0.itemID == manifest.items[0].id }))
        let dirOutcome = try XCTUnwrap(result.operation.outcomes.first(where: { $0.itemID == manifest.items[1].id }))
        let symlinkOutcome = try XCTUnwrap(result.operation.outcomes.first(where: { $0.itemID == manifest.items[2].id }))

        let trashedRegularPath = try XCTUnwrap(regularOutcome.trashPath)
        let trashedDirPath = try XCTUnwrap(dirOutcome.trashPath)
        let trashedSymlinkPath = try XCTUnwrap(symlinkOutcome.trashPath)

        XCTAssertEqual(try fileIdentity(at: trashedRegularPath), initialRegularID)
        XCTAssertEqual(try fileIdentity(at: trashedDirPath), initialDirID)
        XCTAssertEqual(try fileIdentity(at: trashedSymlinkPath), initialSymlinkID)

        // 1. 普通文件占坑冲突：UndoExecutorActor 与直接调用适配器均拒绝且保留占坑文件
        let occupierData = Data("occupier-do-not-overwrite".utf8)
        try occupierData.write(to: regularFileURL)
        let occupierID = try fileIdentity(at: regularFileURL.path)

        XCTAssertThrowsError(
            try restoreAdapter.restoreItem(
                verifiedItem: manifest.items[0],
                from: trashedRegularPath,
                to: regularFileURL.path
            )
        ) { error in
            guard case .restoreConflict = error as? SpaceGuardError else {
                XCTFail("期望 restoreConflict，实际: \(error)")
                return
            }
        }
        XCTAssertEqual(try Data(contentsOf: regularFileURL), occupierData)
        XCTAssertEqual(try fileIdentity(at: regularFileURL.path), occupierID)

        let undoExecutor = try UndoExecutorActor(
            databaseURL: dbURL,
            restoreAdapter: restoreAdapter,
            probe: probe,
            destinationChecker: PosixUndoDestinationChecker(),
            denylist: denylist,
            clock: { Self.baseDate }
        )
        do {
            _ = try await undoExecutor.restore(operationID: manifest.id, itemID: manifest.items[0].id)
            XCTFail("存在占坑文件时必须拒绝还原")
        } catch let error as SpaceGuardError {
            guard case .restoreConflict = error else {
                XCTFail("期望 restoreConflict，实际: \(error)")
                return
            }
        }
        XCTAssertEqual(try Data(contentsOf: regularFileURL), occupierData)

        // 2. 悬空符号链接占坑冲突：直接调用适配器必须拦截（绝不跟随或覆盖）
        try FileManager.default.createSymbolicLink(
            atPath: symlinkURL.path,
            withDestinationPath: rootURL.appendingPathComponent("other-missing").path
        )
        let symlinkOccupierID = try fileIdentity(at: symlinkURL.path)
        XCTAssertThrowsError(
            try restoreAdapter.restoreItem(
                verifiedItem: manifest.items[2],
                from: trashedSymlinkPath,
                to: symlinkURL.path
            )
        ) { error in
            guard case .restoreConflict = error as? SpaceGuardError else {
                XCTFail("期望悬空软链占坑抛出 restoreConflict，实际: \(error)")
                return
            }
        }
        XCTAssertEqual(lstatIdentity(at: symlinkURL.path), symlinkOccupierID)

        // 3. 将占坑对象移至隔离 parking/ 后执行安全还原，三类对象均恢复原身份与内容
        try FileManager.default.moveItem(at: regularFileURL, to: parkingRoot.appendingPathComponent("occupied-reg"))
        try FileManager.default.moveItem(at: symlinkURL, to: parkingRoot.appendingPathComponent("occupied-sym"))

        let restoredRegular = try await undoExecutor.restore(operationID: manifest.id, itemID: manifest.items[0].id)
        let restoredDir = try await undoExecutor.restore(operationID: manifest.id, itemID: manifest.items[1].id)
        let restoredSymlink = try await undoExecutor.restore(operationID: manifest.id, itemID: manifest.items[2].id)

        XCTAssertEqual(restoredRegular.status, .restored)
        XCTAssertEqual(restoredDir.status, .restored)
        XCTAssertEqual(restoredSymlink.status, .restored)
        XCTAssertEqual(try fileIdentity(at: regularFileURL.path), initialRegularID)
        XCTAssertEqual(try Data(contentsOf: regularFileURL), fileData)
        XCTAssertEqual(try fileIdentity(at: nestedDir.path), initialDirID)
        XCTAssertEqual(try Data(contentsOf: innerFileURL), Data("inner-dir-data".utf8))
        XCTAssertEqual(lstatIdentity(at: symlinkURL.path), initialSymlinkID)

        try await undoExecutor.close()
    }

    func testPosixScopedAdaptersRejectScopeEscapeSymlinkParentTamperedIdentityAndDisjointViolations() throws {
        let rawRoot = try XCTUnwrap(tempRootURL)
        let rootPath = try XCTUnwrap(realpathString(rawRoot.path))
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let sourceRoot = rootURL.appendingPathComponent("source", isDirectory: true)
        let trashRoot = rootURL.appendingPathComponent("trash", isDirectory: true)
        let nestedTrash = sourceRoot.appendingPathComponent("nested-trash", isDirectory: true)
        let outsideRoot = rootURL.appendingPathComponent("outside", isDirectory: true)
        let realSubdir = sourceRoot.appendingPathComponent("real-sub", isDirectory: true)
        let symlinkParent = sourceRoot.appendingPathComponent("sym-sub", isDirectory: true)

        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedTrash, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realSubdir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: symlinkParent.path, withDestinationPath: realSubdir.path)

        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)

        // 1. 相同/嵌套根目录或 Denylist 根目录必须在构造时拒绝
        XCTAssertThrowsError(try PosixScopedTrashAdapter(allowedSourceRoot: sourceRoot, trashRoot: sourceRoot, denylist: denylist))
        XCTAssertThrowsError(try PosixScopedTrashAdapter(allowedSourceRoot: sourceRoot, trashRoot: nestedTrash, denylist: denylist))
        XCTAssertThrowsError(try PosixNoOverwriteUndoRestoreAdapter(trashRoot: nestedTrash, allowedRestoreRoot: sourceRoot, denylist: denylist))
        XCTAssertThrowsError(try PosixScopedTrashAdapter(allowedSourceRoot: URL(fileURLWithPath: "/System/Library"), trashRoot: trashRoot, denylist: denylist))

        let trashAdapter = try PosixScopedTrashAdapter(
            allowedSourceRoot: sourceRoot,
            trashRoot: trashRoot,
            denylist: denylist
        )
        let restoreAdapter = try PosixNoOverwriteUndoRestoreAdapter(
            trashRoot: trashRoot,
            allowedRestoreRoot: sourceRoot,
            denylist: denylist
        )

        // 2. 越界路径与父路径包含符号链接必须被 openat(O_NOFOLLOW) 拦截
        let outsideFile = outsideRoot.appendingPathComponent("escape.bin")
        try Data("escape".utf8).write(to: outsideFile)
        let outsideItem = try makeManifestItem(at: outsideFile.path)
        XCTAssertThrowsError(try trashAdapter.moveToTrash(verifiedItem: outsideItem, resolvedPath: outsideFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))

        let targetInRealSub = realSubdir.appendingPathComponent("target.bin")
        try Data("payload-1234".utf8).write(to: targetInRealSub)
        let viaSymParentPath = symlinkParent.appendingPathComponent("target.bin").path
        let realTargetItem = try makeManifestItem(at: targetInRealSub.path)
        let viaSymItem = try makeManifestItem(at: viaSymParentPath)

        // canonicalPath 与 resolvedPath 相对路径段不一致 -> 拒绝
        XCTAssertThrowsError(try trashAdapter.moveToTrash(verifiedItem: viaSymItem, resolvedPath: targetInRealSub.path))
        // canonicalPath 与 resolvedPath 均经由符号链接父目录 -> openat(O_NOFOLLOW) 触发 ELOOP 拒绝
        XCTAssertThrowsError(try trashAdapter.moveToTrash(verifiedItem: viaSymItem, resolvedPath: viaSymParentPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetInRealSub.path))

        // 3. 大小或 mtime 篡改必须拒绝搬移
        let wrongSizeItem = OperationManifestItem(
            id: realTargetItem.id,
            identity: realTargetItem.identity,
            canonicalPath: realTargetItem.canonicalPath,
            fileType: realTargetItem.fileType,
            logicalBytes: realTargetItem.logicalBytes + 1,
            modifiedAt: realTargetItem.modifiedAt,
            riskLevel: .r1
        )
        XCTAssertThrowsError(try trashAdapter.moveToTrash(verifiedItem: wrongSizeItem, resolvedPath: targetInRealSub.path))

        let wrongMtimeItem = OperationManifestItem(
            id: realTargetItem.id,
            identity: realTargetItem.identity,
            canonicalPath: realTargetItem.canonicalPath,
            fileType: realTargetItem.fileType,
            logicalBytes: realTargetItem.logicalBytes,
            modifiedAt: Self.baseDate.addingTimeInterval(-3600),
            riskLevel: .r1
        )
        XCTAssertThrowsError(try trashAdapter.moveToTrash(verifiedItem: wrongMtimeItem, resolvedPath: targetInRealSub.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetInRealSub.path))

        // 4. RENAME_EXCL 首选废纸篓名称已存在时绝不覆盖已有文件，自动重试下一个唯一名成功
        let existingTrashName = "collide-target.bin"
        let existingTrashFile = trashRoot.appendingPathComponent(existingTrashName)
        let existingTrashData = Data("already-in-trash".utf8)
        try existingTrashData.write(to: existingTrashFile)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.withLock {
                    value += 1
                    return value
                }
            }
        }
        let counter = Counter()
        let retryingAdapter = try PosixScopedTrashAdapter(
            allowedSourceRoot: sourceRoot,
            trashRoot: trashRoot,
            denylist: denylist,
            uniqueNameGenerator: { _ in
                counter.next() == 1 ? existingTrashName : "unique-\(UUID().uuidString).bin"
            }
        )
        let movedPath = try retryingAdapter.moveToTrash(
            verifiedItem: realTargetItem,
            resolvedPath: targetInRealSub.path
        )
        XCTAssertNotEqual(movedPath, existingTrashFile.path)
        XCTAssertEqual(try Data(contentsOf: existingTrashFile), existingTrashData)
        XCTAssertEqual(try fileIdentity(at: movedPath), realTargetItem.identity)

        // 5. 还原时废纸篓文件被替换为同大小不同 fileID 对象、或还原路径与原清单不一致、或含软链父目录均须拒绝
        let fakeTrashFile = trashRoot.appendingPathComponent("fake-same-size.bin")
        try Data("payload-XXXX".utf8).write(to: fakeTrashFile)
        XCTAssertThrowsError(
            try restoreAdapter.restoreItem(
                verifiedItem: realTargetItem,
                from: fakeTrashFile.path,
                to: targetInRealSub.path
            )
        )
        XCTAssertThrowsError(
            try restoreAdapter.restoreItem(
                verifiedItem: realTargetItem,
                from: movedPath,
                to: realSubdir.appendingPathComponent("other-name.bin").path
            )
        )
        XCTAssertThrowsError(
            try restoreAdapter.restoreItem(
                verifiedItem: viaSymItem,
                from: movedPath,
                to: viaSymParentPath
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedPath))
    }

    private func realpathString(_ path: String) -> String? {
        guard let cPtr = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(cPtr) }
        return String(cString: cPtr)
    }

    private func lstatIdentity(at path: String) -> FileIdentity? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        return PosixReadOnlyTargetProbe.fileIdentity(from: st)
    }

    private func fileIdentity(at path: String) throws -> FileIdentity {
        try XCTUnwrap(lstatIdentity(at: path))
    }

    private func makeManifestItem(at path: String) throws -> OperationManifestItem {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "lstat", path: path, errnoCode: errno)
        }
        return OperationManifestItem(
            identity: PosixReadOnlyTargetProbe.fileIdentity(from: st),
            canonicalPath: path,
            fileType: PosixReadOnlyTargetProbe.mapPosixFileType(st.st_mode),
            logicalBytes: Int64(st.st_size),
            modifiedAt: PosixReadOnlyTargetProbe.dateFromTimespec(st.st_mtimespec),
            riskLevel: .r1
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
