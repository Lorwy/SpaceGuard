import Darwin
import Foundation
import XCTest
@testable import SpaceGuardCore
@testable import SpaceGuardDeletion
@testable import SpaceGuardStorage

/// 非提权废纸篓执行、部分失败记账、断点恢复与冲突安全不覆盖撤销单元测试（纯合成临时目录与 SQLite 账本）。
final class ExecutionTests: XCTestCase {
    private var tempRootURL: URL?
    private static let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        let rawTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardExecutionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawTemp, withIntermediateDirectories: true)
        let resolvedRoot = Self.resolveRealPath(rawTemp.path)
        tempRootURL = URL(fileURLWithPath: resolvedRoot, isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let root = tempRootURL {
            // 确保测试中可能 chmod 000 的子目录恢复权限后再清理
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

    // MARK: - 1. 正常移入模拟废纸篓、逐项记账与实测释放分离

    func testExecuteMovesItemsToSimulatedTrashAndSeparatesMeasuredCapacity() async throws {
        let env = try makeTestEnvironment()
        let fileA = try createSyntheticFile(named: "cache-a.bin", contents: Data(repeating: 0x41, count: 2048))
        let fileB = try createSyntheticFile(named: "cache-b.bin", contents: Data(repeating: 0x42, count: 4096))

        let manifest = try buildManifest(paths: [fileA, fileB], estimatedBytes: [2048, 4096])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let measurer = SequenceCapacityMeasurer(readings: [10_000, 14_096])
        let executor = try makeExecutor(
            env: env,
            authority: authority,
            capacityMeasurer: measurer
        )
        defer { Task { try? await executor.close() } }

        let result = try await executor.execute(manifest: manifest, authorization: auth)

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.manifest.estimatedReclaimableBytes, 6144)
        XCTAssertEqual(result.actualFreedBytes, 4096)
        XCTAssertEqual(result.outcomes.count, 2)
        XCTAssertTrue(result.outcomes.allSatisfy { $0.status == .completed && $0.trashPath != nil })
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB))
        for outcome in result.outcomes {
            if let trashPath = outcome.trashPath {
                XCTAssertTrue(FileManager.default.fileExists(atPath: trashPath))
            }
        }
    }

    func testExecuteRecordsNilMeasuredFreedBytesWhenCapacityUnavailable() async throws {
        let env = try makeTestEnvironment()
        let fileA = try createSyntheticFile(named: "unmeasurable.bin", contents: Data(repeating: 0x55, count: 1024))
        let manifest = try buildManifest(paths: [fileA], estimatedBytes: [1024])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        defer { Task { try? await executor.close() } }

        let result = try await executor.execute(manifest: manifest, authorization: auth)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.manifest.estimatedReclaimableBytes, 1024)
        XCTAssertNil(result.actualFreedBytes)
    }

    // MARK: - 2. 单项 TOCTOU 漂移 / Denylist 拦截不影响其他条目

    func testPartialTOCTOUDriftMarksMismatchWithoutBlockingValidSiblings() async throws {
        let env = try makeTestEnvironment()
        let file1 = try createSyntheticFile(named: "valid-1.log", contents: Data(repeating: 0x01, count: 512))
        let file2 = try createSyntheticFile(named: "drifted-2.log", contents: Data(repeating: 0x02, count: 512))
        let file3 = try createSyntheticFile(named: "valid-3.log", contents: Data(repeating: 0x03, count: 512))

        let manifest = try buildManifest(paths: [file1, file2, file3], estimatedBytes: [512, 512, 512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        // 在授权签发后、执行前篡改 file2 的内容，制造真实 lstat TOCTOU 漂移
        try Data(repeating: 0x99, count: 2048).write(to: URL(fileURLWithPath: file2))

        let executor = try makeExecutor(env: env, authority: authority)
        defer { Task { try? await executor.close() } }

        let result = try await executor.execute(manifest: manifest, authorization: auth)

        XCTAssertEqual(result.status, .partiallyCompleted)
        XCTAssertEqual(result.outcomes.count, 3)
        XCTAssertEqual(result.outcomes[0].status, .completed)
        XCTAssertEqual(result.outcomes[1].status, .toctouMismatch)
        XCTAssertNil(result.outcomes[1].trashPath)
        XCTAssertEqual(result.outcomes[2].status, .completed)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file3))
    }

    func testZeroIdentityOrDenylistProbeObservationSkippedWithoutBlockingOthers() async throws {
        let env = try makeTestEnvironment()
        let file1 = try createSyntheticFile(named: "ok.bin", contents: Data(repeating: 0x11, count: 256))
        let file2 = try createSyntheticFile(named: "zero-id.bin", contents: Data(repeating: 0x22, count: 256))
        let file3 = try createSyntheticFile(named: "denylist-escape.bin", contents: Data(repeating: 0x33, count: 256))

        let manifest = try buildManifest(paths: [file1, file2, file3], estimatedBytes: [256, 256, 256])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let item1ID = manifest.items[0].id
        let item2ID = manifest.items[1].id
        let item3ID = manifest.items[2].id
        let realProbe = PosixReadOnlyTargetProbe()

        let customProbe = OverrideTargetProbe { item in
            if item.id == item2ID {
                return LiveTargetObservation(
                    resolvedPath: item.canonicalPath,
                    observedIdentity: FileIdentity(volumeID: 0, fileID: 0),
                    observedFileType: item.fileType,
                    observedLogicalBytes: item.logicalBytes,
                    observedModifiedAt: item.modifiedAt
                )
            }
            if item.id == item3ID {
                return LiveTargetObservation(
                    resolvedPath: "/System/Library/CoreServices/boot.efi",
                    observedIdentity: item.identity,
                    observedFileType: item.fileType,
                    observedLogicalBytes: item.logicalBytes,
                    observedModifiedAt: item.modifiedAt
                )
            }
            return try realProbe.probe(item: item)
        }

        let executor = try makeExecutor(
            env: env,
            authority: authority,
            probe: customProbe
        )
        defer { Task { try? await executor.close() } }

        let result = try await executor.execute(manifest: manifest, authorization: auth)
        let byID = Dictionary(uniqueKeysWithValues: result.outcomes.map { ($0.itemID, $0) })

        XCTAssertEqual(result.status, .partiallyCompleted)
        XCTAssertEqual(byID[item1ID]?.status, .completed)
        XCTAssertEqual(byID[item2ID]?.status, .toctouMismatch)
        XCTAssertEqual(byID[item3ID]?.status, .toctouMismatch)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file2))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file3))
    }

    // MARK: - 3. 中途取消与授权撤销

    func testMidRunCancellationSkipsRemainingItems() async throws {
        let env = try makeTestEnvironment()
        let file1 = try createSyntheticFile(named: "cancel-1.bin", contents: Data(repeating: 0x0A, count: 128))
        let file2 = try createSyntheticFile(named: "cancel-2.bin", contents: Data(repeating: 0x0B, count: 128))

        let manifest = try buildManifest(paths: [file1, file2], estimatedBytes: [128, 128])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let flag = CancellationFlag()
        let countingTrash = RecordingTrashAdapter(wrapping: env.trashAdapter) {
            flag.cancel()
        }

        let executor = try makeExecutor(
            env: env,
            authority: authority,
            trashAdapter: countingTrash
        )
        defer { Task { try? await executor.close() } }

        let result = try await executor.execute(
            manifest: manifest,
            authorization: auth,
            cancellationCheck: { flag.isCancelled }
        )

        XCTAssertEqual(result.status, .partiallyCompleted)
        XCTAssertEqual(result.outcomes[0].status, .completed)
        XCTAssertEqual(result.outcomes[1].status, .skipped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file2))
        XCTAssertEqual(countingTrash.trashedPaths.count, 1)
    }

    func testRevokedAuthorizationBeforeExecutionProducesCancelledStatus() async throws {
        let env = try makeTestEnvironment()
        let file1 = try createSyntheticFile(named: "revoked-1.bin", contents: Data(repeating: 0x0C, count: 128))
        let manifest = try buildManifest(paths: [file1], estimatedBytes: [128])

        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)
        await authority.revoke(authorizationID: auth.id, at: Self.baseDate, reason: "测试撤销")

        let executor = try makeExecutor(env: env, authority: authority)
        defer { Task { try? await executor.close() } }

        let result = try await executor.execute(manifest: manifest, authorization: auth)

        XCTAssertEqual(result.status, .cancelled)
        XCTAssertNil(result.actualFreedBytes)
        XCTAssertEqual(result.outcomes.first?.status, .skipped)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file1))
    }

    // MARK: - 4. 幂等重试与断点恢复

    func testResumePendingOperationAndIdempotentRetry() async throws {
        let env = try makeTestEnvironment()
        let file1 = try createSyntheticFile(named: "resume-1.bin", contents: Data(repeating: 0x10, count: 512))
        let file2 = try createSyntheticFile(named: "resume-2.bin", contents: Data(repeating: 0x20, count: 512))

        let manifest = try buildManifest(paths: [file1, file2], estimatedBytes: [512, 512])
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let recordingTrash = RecordingTrashAdapter(wrapping: env.trashAdapter)
        let executor = try makeExecutor(
            env: env,
            authority: authority,
            trashAdapter: recordingTrash
        )
        defer { Task { try? await executor.close() } }

        // 第一轮仅处理第 1 项模拟进程中断
        let interrupted = try await executor.execute(manifest: manifest, authorization: auth, stepLimit: 1)
        XCTAssertEqual(interrupted.status, .pending)
        XCTAssertEqual(interrupted.outcomes[0].status, .completed)
        XCTAssertEqual(interrupted.outcomes[1].status, .pending)
        XCTAssertEqual(recordingTrash.trashedPaths, [file1])

        // 第二轮使用同一清单断点恢复：仅处理剩余 .pending 条目
        let resumed = try await executor.execute(manifest: manifest, authorization: auth)
        XCTAssertEqual(resumed.status, .completed)
        XCTAssertEqual(resumed.outcomes[0].status, .completed)
        XCTAssertEqual(resumed.outcomes[1].status, .completed)
        XCTAssertEqual(recordingTrash.trashedPaths, [file1, file2])

        // 第三轮对已终态清单幂等重试：直接返回持久结果，不重复移入废纸篓
        let replayed = try await executor.execute(manifest: manifest, authorization: auth)
        XCTAssertEqual(replayed, resumed)
        XCTAssertEqual(recordingTrash.trashedPaths, [file1, file2])
    }

    func testTamperedManifestWithSameIDIsRejected() async throws {
        let env = try makeTestEnvironment()
        let file1 = try createSyntheticFile(named: "orig.bin", contents: Data(repeating: 0x31, count: 256))
        let manifestID = UUID()
        let manifest = try buildManifest(id: manifestID, paths: [file1], estimatedBytes: [256])

        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        defer { Task { try? await executor.close() } }

        _ = try await executor.execute(manifest: manifest, authorization: auth)

        let tamperedItem = OperationManifestItem(
            id: manifest.items[0].id,
            identity: manifest.items[0].identity,
            canonicalPath: file1,
            fileType: .regularFile,
            logicalBytes: 999_999,
            modifiedAt: manifest.items[0].modifiedAt,
            riskLevel: .r1
        )
        let tamperedManifest = OperationManifest(
            id: manifestID,
            createdAt: manifest.createdAt,
            operationType: .cleanup,
            items: [tamperedItem],
            estimatedReclaimableBytes: 999_999
        )

        do {
            _ = try await executor.execute(manifest: tamperedManifest, authorization: auth)
            XCTFail("篡改同 ID 清单内容应被拒绝")
        } catch let error as SpaceGuardError {
            guard case .toctouMismatch = error else {
                XCTFail("期望抛出 toctouMismatch，实际为: \(error)")
                return
            }
        }
    }

    // MARK: - 5. 冲突安全不覆盖撤销

    func testUndoRestoreSuccessAndPreservesAuditTrail() async throws {
        let env = try makeTestEnvironment()
        let payload = Data("restore-me-safely".utf8)
        let filePath = try createSyntheticFile(named: "undo-ok.txt", contents: payload)
        let manifest = try buildManifest(paths: [filePath], estimatedBytes: [Int64(payload.count)])

        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let executed = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        let itemID = manifest.items[0].id
        let trashPath = executed.outcomes[0].trashPath
        XCTAssertNotNil(trashPath)

        let undoActor = try UndoExecutorActor(databaseURL: env.databaseURL, denylist: env.denylist)
        let restoredOutcome = try await undoActor.restore(operationID: manifest.id, itemID: itemID)
        try await undoActor.close()

        XCTAssertEqual(restoredOutcome.status, .restored)
        XCTAssertEqual(restoredOutcome.trashPath, trashPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: filePath))
        let restoredData = try Data(contentsOf: URL(fileURLWithPath: filePath))
        XCTAssertEqual(restoredData, payload)
        if let trashPath {
            XCTAssertFalse(FileManager.default.fileExists(atPath: trashPath))
        }
    }

    func testUndoRejectsExistingFileAndDanglingSymlinkAndInaccessibleParent() async throws {
        let env = try makeTestEnvironment()
        let regularConflictPath = try createSyntheticFile(named: "conflict-file.txt", contents: Data("orig".utf8))
        let danglingPath = try createSyntheticFile(named: "conflict-symlink.txt", contents: Data("sym".utf8))

        let lockedDir = try createSubdirectory(named: "locked-parent")
        let lockedFilePath = try createSyntheticFile(
            named: "inside-locked.txt",
            inDirectory: lockedDir,
            contents: Data("locked".utf8)
        )

        let manifest = try buildManifest(
            paths: [regularConflictPath, danglingPath, lockedFilePath],
            estimatedBytes: [4, 3, 6]
        )
        let authority = AuthorizationAuthority()
        let auth = try await issueR1Authorization(authority: authority, manifest: manifest)

        let executor = try makeExecutor(env: env, authority: authority)
        let executed = try await executor.execute(manifest: manifest, authorization: auth)
        try await executor.close()

        // 1. 原路径出现新的普通文件
        let replacementData = Data("do-not-overwrite".utf8)
        try replacementData.write(to: URL(fileURLWithPath: regularConflictPath))

        // 2. 原路径出现悬空符号链接（fileExists 返回 false，必须由 lstat 拦截）
        let nonexistentTarget = env.rootURL.appendingPathComponent("missing-target-\(UUID().uuidString)").path
        try FileManager.default.createSymbolicLink(atPath: danglingPath, withDestinationPath: nonexistentTarget)
        XCTAssertFalse(FileManager.default.fileExists(atPath: danglingPath))

        // 3. 父目录 chmod 000 不可访问（lstat 返回 EACCES != ENOENT）
        XCTAssertEqual(chmod(lockedDir.path, 0o000), 0)
        defer { _ = chmod(lockedDir.path, 0o755) }

        let undoActor = try UndoExecutorActor(databaseURL: env.databaseURL, denylist: env.denylist)
        defer { Task { try? await undoActor.close() } }

        for (index, item) in manifest.items.enumerated() {
            do {
                _ = try await undoActor.restore(operationID: manifest.id, itemID: item.id)
                XCTFail("冲突场景应拒绝还原: \(item.canonicalPath)")
            } catch let error as SpaceGuardError {
                guard case .restoreConflict = error else {
                    XCTFail("期望抛出 restoreConflict，实际为: \(error)")
                    return
                }
            }
            if let trashPath = executed.outcomes[index].trashPath {
                var st = stat()
                XCTAssertEqual(lstat(trashPath, &st), 0, "废纸篓源文件必须完好保留")
            }
        }

        // 验证普通冲突文件内容未被覆盖
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: regularConflictPath)), replacementData)
        // 验证悬空符号链接未被覆盖
        var linkStat = stat()
        XCTAssertEqual(lstat(danglingPath, &linkStat), 0)
        XCTAssertEqual(linkStat.st_mode & S_IFMT, S_IFLNK)
    }

    // MARK: - 测试夹具辅助

    private struct TestEnvironment {
        let rootURL: URL
        let databaseURL: URL
        let trashAdapter: SimulatedDirectoryTrashAdapter
        let denylist: HardcodedDenylist
    }

    private func makeExecutor(
        env: TestEnvironment,
        authority: AuthorizationAuthority,
        probe: any ReadOnlyTargetProbing = PosixReadOnlyTargetProbe(),
        trashAdapter: (any TrashAdapting)? = nil,
        capacityMeasurer: any VolumeCapacityMeasuring = UnavailableCapacityMeasurer()
    ) throws -> DeletionExecutorActor {
        let fixedNow = Self.baseDate
        return try DeletionExecutorActor(
            databaseURL: env.databaseURL,
            authority: authority,
            probe: probe,
            trashAdapter: trashAdapter ?? env.trashAdapter,
            capacityMeasurer: capacityMeasurer,
            denylist: env.denylist,
            clock: { fixedNow }
        )
    }

    private func makeTestEnvironment() throws -> TestEnvironment {
        guard let root = tempRootURL else {
            throw SpaceGuardError.storageError(reason: "临时测试根目录未初始化")
        }
        let dbURL = root.appendingPathComponent("ledger.sqlite")
        let trashURL = root.appendingPathComponent("SimulatedTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashURL, withIntermediateDirectories: true)
        return TestEnvironment(
            rootURL: root,
            databaseURL: dbURL,
            trashAdapter: SimulatedDirectoryTrashAdapter(trashDirectoryURL: trashURL),
            denylist: HardcodedDenylist(homeDirectory: "/Users/alice")
        )
    }

    private func createSubdirectory(named name: String) throws -> URL {
        guard let root = tempRootURL else {
            throw SpaceGuardError.storageError(reason: "临时测试根目录未初始化")
        }
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func createSyntheticFile(
        named name: String,
        inDirectory directory: URL? = nil,
        contents: Data
    ) throws -> String {
        guard let baseDir = directory ?? tempRootURL else {
            throw SpaceGuardError.storageError(reason: "临时测试根目录未初始化")
        }
        let fileURL = baseDir.appendingPathComponent(name)
        try contents.write(to: fileURL)
        return fileURL.path
    }

    private func buildManifest(
        id: UUID = UUID(),
        paths: [String],
        estimatedBytes: [Int64?]
    ) throws -> OperationManifest {
        let probe = PosixReadOnlyTargetProbe()
        var candidates: [DeletionCandidate] = []
        for (index, path) in paths.enumerated() {
            let dummyItem = OperationManifestItem(
                identity: FileIdentity(volumeID: 1, fileID: UInt64(index + 1)),
                canonicalPath: path,
                fileType: .regularFile,
                logicalBytes: 0,
                modifiedAt: nil,
                riskLevel: .r1
            )
            guard let obs = try probe.probe(item: dummyItem),
                  let identity = obs.targetSnapshot.observedIdentity,
                  let fileType = obs.targetSnapshot.observedFileType,
                  let logicalBytes = obs.observedLogicalBytes else {
                throw SpaceGuardError.toctouMismatch(path: path, reason: "测试文件采样失败")
            }
            candidates.append(
                DeletionCandidate(
                    identity: identity,
                    canonicalPath: path,
                    resolvedPath: obs.targetSnapshot.resolvedPath,
                    fileType: fileType,
                    logicalBytes: logicalBytes,
                    estimatedReclaimableBytes: estimatedBytes[index],
                    modifiedAt: obs.observedModifiedAt,
                    riskLevel: .r1,
                    isSelected: true
                )
            )
        }
        return try ManifestBuilder.build(
            from: candidates,
            operationType: .cleanup,
            denylist: HardcodedDenylist(homeDirectory: "/Users/alice"),
            manifestID: id,
            createdAt: Self.baseDate
        )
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
            denylist: HardcodedDenylist(homeDirectory: "/Users/alice")
        )
    }

    private static func resolveRealPath(_ path: String) -> String {
        guard let cResolved = realpath(path, nil) else {
            return path
        }
        defer { free(cResolved) }
        return String(cString: cResolved)
    }
}

// MARK: - 注入测试替身

private final class SequenceCapacityMeasurer: VolumeCapacityMeasuring, @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [Int64?]

    init(readings: [Int64?]) {
        self.readings = readings
    }

    func availableCapacityBytes(forPath path: String) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        guard !readings.isEmpty else { return nil }
        return readings.removeFirst()
    }
}

private struct UnavailableCapacityMeasurer: VolumeCapacityMeasuring {
    func availableCapacityBytes(forPath path: String) -> Int64? { nil }
}

private struct OverrideTargetProbe: ReadOnlyTargetProbing {
    let handler: @Sendable (OperationManifestItem) throws -> LiveTargetObservation?

    func probe(item: OperationManifestItem) throws -> LiveTargetObservation? {
        try handler(item)
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
    }
}

private final class RecordingTrashAdapter: TrashAdapting, @unchecked Sendable {
    private let lock = NSLock()
    private let inner: any TrashAdapting
    private let onTrashed: (@Sendable () -> Void)?
    private var recorded: [String] = []

    init(wrapping inner: any TrashAdapting, onTrashed: (@Sendable () -> Void)? = nil) {
        self.inner = inner
        self.onTrashed = onTrashed
    }

    var trashedPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func moveToTrash(at verifiedPath: String) throws -> String {
        let result = try inner.moveToTrash(at: verifiedPath)
        lock.lock()
        recorded.append(verifiedPath)
        lock.unlock()
        onTrashed?()
        return result
    }
}
