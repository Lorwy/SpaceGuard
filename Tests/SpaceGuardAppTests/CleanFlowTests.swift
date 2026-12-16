import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardRules
@testable import SpaceGuardStorage
import SwiftUI
import XCTest
@testable import SpaceGuardApp

// MARK: - 纯内存/临时库安全替身（不触碰真实个人目录、真实废纸篓或系统权限）

private struct FakeFileEntry: Sendable {
    var identity: FileIdentity
    var fileType: FileEntryType
    var logicalBytes: Int64
    var modifiedAt: Date
    var resolvedPath: String?
}

private final class InMemoryFileSystem: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: FakeFileEntry] = [:]
    private(set) var trashCallCount: Int = 0
    private(set) var restoreCallCount: Int = 0
    var trashDestinationPrefix: String = "/Users/alice/.Trash"

    func putFile(
        path: String,
        fileID: UInt64,
        volumeID: UInt64 = 10,
        size: Int64 = 4096,
        modifiedAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        resolvedPath: String? = nil
    ) {
        lock.withLock {
            entries[path] = FakeFileEntry(
                identity: FileIdentity(volumeID: volumeID, fileID: fileID),
                fileType: .regularFile,
                logicalBytes: size,
                modifiedAt: modifiedAt,
                resolvedPath: resolvedPath ?? path
            )
        }
    }

    func mutateSize(path: String, newSize: Int64) {
        lock.withLock {
            if var entry = entries[path] {
                entry.logicalBytes = newSize
                entries[path] = entry
            }
        }
    }

    func exists(at path: String) -> Bool {
        lock.withLock { entries[path] != nil }
    }

    func entry(at path: String) -> FakeFileEntry? {
        lock.withLock { entries[path] }
    }

    func moveToTrash(verifiedPath: String) throws -> String {
        try lock.withLock {
            trashCallCount += 1
            guard let existing = entries.removeValue(forKey: verifiedPath) else {
                throw SpaceGuardError.systemCallFailed(operation: "trash", path: verifiedPath, errnoCode: ENOENT)
            }
            let fileName = URL(fileURLWithPath: verifiedPath).lastPathComponent
            let trashPath = "\(trashDestinationPrefix)/\(UUID().uuidString)-\(fileName)"
            entries[trashPath] = FakeFileEntry(
                identity: existing.identity,
                fileType: existing.fileType,
                logicalBytes: existing.logicalBytes,
                modifiedAt: existing.modifiedAt,
                resolvedPath: trashPath
            )
            return trashPath
        }
    }

    func restoreItem(from trashPath: String, to originalPath: String) throws {
        try lock.withLock {
            restoreCallCount += 1
            guard entries[originalPath] == nil else {
                throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
            }
            guard let trashed = entries.removeValue(forKey: trashPath) else {
                throw SpaceGuardError.systemCallFailed(operation: "restore", path: trashPath, errnoCode: ENOENT)
            }
            entries[originalPath] = FakeFileEntry(
                identity: trashed.identity,
                fileType: trashed.fileType,
                logicalBytes: trashed.logicalBytes,
                modifiedAt: trashed.modifiedAt,
                resolvedPath: originalPath
            )
        }
    }
}

private struct InMemoryProbe: ReadOnlyTargetProbing {
    let fs: InMemoryFileSystem

    func probe(item: OperationManifestItem) throws -> LiveTargetObservation? {
        guard let entry = fs.entry(at: item.canonicalPath) else { return nil }
        return LiveTargetObservation(
            resolvedPath: entry.resolvedPath,
            observedIdentity: entry.identity,
            observedFileType: entry.fileType,
            observedLogicalBytes: entry.logicalBytes,
            observedModifiedAt: entry.modifiedAt
        )
    }
}

private struct InMemoryTrashAdapter: TrashAdapting {
    let fs: InMemoryFileSystem

    func moveToTrash(at verifiedPath: String) throws -> String {
        try fs.moveToTrash(verifiedPath: verifiedPath)
    }
}

private struct InMemoryUndoRestoreAdapter: UndoRestoreAdapting {
    let fs: InMemoryFileSystem

    func restoreItem(from trashPath: String, to originalPath: String) throws {
        try fs.restoreItem(from: trashPath, to: originalPath)
    }
}

private struct InMemoryUndoDestinationChecker: UndoDestinationChecking {
    let fs: InMemoryFileSystem

    func validateDestinationSafeForRestore(originalPath: String, trashPath: String) throws {
        if fs.exists(at: originalPath) {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
        guard fs.exists(at: trashPath) else {
            throw SpaceGuardError.systemCallFailed(operation: "lstat", path: trashPath, errnoCode: ENOENT)
        }
    }
}

private final class SequenceCapacityMeasurer: VolumeCapacityMeasuring, @unchecked Sendable {
    private let lock = NSLock()
    private let values: [Int64?]
    private var index = 0

    init(values: [Int64?]) {
        self.values = values
    }

    func availableCapacityBytes(forPath path: String) -> Int64? {
        lock.withLock {
            guard !values.isEmpty else { return nil }
            let current = values[min(index, values.count - 1)]
            index += 1
            return current
        }
    }
}

private actor MockOTAFetcher: OTAFetching {
    private var payload: OTAFetchPayload

    init(payload: OTAFetchPayload) {
        self.payload = payload
    }

    func setPayload(_ next: OTAFetchPayload) {
        self.payload = next
    }

    func fetchLatest() async throws -> OTAFetchPayload {
        payload
    }
}

private struct DeterministicWaitTimeoutError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 共享受锁单终态等待门：保证无论“信号 / 超时 / 取消”与“continuation 登记”谁先发生，
/// 均恰好以单一终态完成一次 `CheckedContinuation`，绝不遗漏唤醒或二次恢复。
private final class BoundedWaiterGate: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Void, Error>)
        case completed(Result<Void, Error>)
    }

    private let lock = NSLock()
    private var state: State = .pending

    func register(_ continuation: CheckedContinuation<Void, Error>) {
        let immediate: Result<Void, Error>? = lock.withLock {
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

    func complete(with result: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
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

private func awaitWaiterWithTimeout(
    description: String,
    timeoutSeconds: TimeInterval = 2.0,
    enqueue: @escaping @Sendable (_ waiterID: UUID, _ gate: BoundedWaiterGate) -> Bool,
    removeWaiter: @escaping @Sendable (_ waiterID: UUID) -> BoundedWaiterGate?
) async throws {
    let waiterID = UUID()
    let gate = BoundedWaiterGate()
    if enqueue(waiterID, gate) {
        return
    }
    try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    gate.register(cont)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                let error = DeterministicWaitTimeoutError(message: "\(description)（\(timeoutSeconds)s 超时）")
                if let pendingGate = removeWaiter(waiterID) {
                    pendingGate.complete(with: .failure(error))
                } else {
                    gate.complete(with: .failure(error))
                }
                throw error
            }
            _ = try await group.next()
            group.cancelAll()
        }
    } onCancel: {
        if let pendingGate = removeWaiter(waiterID) {
            pendingGate.complete(with: .failure(CancellationError()))
        } else {
            gate.complete(with: .failure(CancellationError()))
        }
    }
}

/// 同步受锁按 Key 管理的有界等待门闩，彻底消除异步队列调度竞态并严格锁外唤醒。
private final class ScopedWaiterLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var signaledKeys: Set<String> = []
    private var waiters: [String: [(id: UUID, gate: BoundedWaiterGate)]] = [:]

    func reset(key: String) {
        lock.withLock {
            _ = signaledKeys.remove(key)
        }
    }

    func signal(key: String) {
        let ready: [BoundedWaiterGate] = lock.withLock {
            signaledKeys.insert(key)
            let pending = waiters.removeValue(forKey: key) ?? []
            return pending.map(\.gate)
        }
        ready.forEach { $0.complete(with: .success(())) }
    }

    func wait(key: String, description: String, timeoutSeconds: TimeInterval = 2.0) async throws {
        try await awaitWaiterWithTimeout(
            description: description,
            timeoutSeconds: timeoutSeconds,
            enqueue: { [self] waiterID, gate in
                lock.withLock {
                    if signaledKeys.contains(key) {
                        return true
                    }
                    waiters[key, default: []].append((id: waiterID, gate: gate))
                    return false
                }
            },
            removeWaiter: { [self] waiterID in
                lock.withLock {
                    guard var list = waiters[key],
                          let idx = list.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    let removed = list.remove(at: idx)
                    if list.isEmpty {
                        waiters.removeValue(forKey: key)
                    } else {
                        waiters[key] = list
                    }
                    return removed.gate
                }
            }
        )
    }

    func cancelAllWaiters() {
        let pending: [BoundedWaiterGate] = lock.withLock {
            signaledKeys.removeAll()
            let all = waiters.values.flatMap { $0 }.map(\.gate)
            waiters.removeAll()
            return all
        }
        pending.forEach { $0.complete(with: .failure(CancellationError())) }
    }
}

private actor ControlledTransactionService: CleanTransactionServicing {
    private var heldPreflightManifestIDs: Set<UUID> = []
    private var preflightContinuations: [UUID: CheckedContinuation<StaticPreflightReport, Error>] = [:]
    private var preflightCounts: [UUID: Int] = [:]

    private var shouldHoldAuthorization = false
    private var authContinuation: CheckedContinuation<DeletionAuthorization, Error>?
    private var fixedAuthorization: DeletionAuthorization?
    private var revokedIDs: [UUID] = []

    private var shouldHoldExecution = false
    private var execContinuation: CheckedContinuation<DeletionExecutionResult, Error>?
    private var latestCancellationCheck: (@Sendable () -> Bool)?
    private var execCount = 0

    private let waiterLatch = ScopedWaiterLatch()

    private static func preflightKey(for manifestID: UUID) -> String {
        "preflight:\(manifestID.uuidString)"
    }

    func holdNextPreflight(for manifestID: UUID) {
        waiterLatch.reset(key: Self.preflightKey(for: manifestID))
        heldPreflightManifestIDs.insert(manifestID)
    }

    nonisolated func waitUntilPreflightStarted(for manifestID: UUID, timeoutSeconds: TimeInterval = 2.0) async throws {
        try await waiterLatch.wait(
            key: Self.preflightKey(for: manifestID),
            description: "等待预检任务进入挂起（\(manifestID.uuidString)）",
            timeoutSeconds: timeoutSeconds
        )
    }

    func resumeHeldPreflight(for manifestID: UUID, result: Result<StaticPreflightReport, Error>) {
        guard let continuation = preflightContinuations.removeValue(forKey: manifestID) else { return }
        continuation.resume(with: result)
    }

    func preflightCount(for manifestID: UUID) -> Int {
        preflightCounts[manifestID, default: 0]
    }

    func setFixedAuthorization(_ auth: DeletionAuthorization) {
        fixedAuthorization = auth
    }

    func holdNextAuthorization() {
        waiterLatch.reset(key: "auth")
        shouldHoldAuthorization = true
    }

    nonisolated func waitUntilAuthorizationStarted(timeoutSeconds: TimeInterval = 2.0) async throws {
        try await waiterLatch.wait(
            key: "auth",
            description: "等待授权请求进入挂起",
            timeoutSeconds: timeoutSeconds
        )
    }

    func resumeHeldAuthorization(with result: Result<DeletionAuthorization, Error>) {
        guard let continuation = authContinuation else { return }
        authContinuation = nil
        continuation.resume(with: result)
    }

    func holdNextExecution() {
        waiterLatch.reset(key: "exec")
        shouldHoldExecution = true
    }

    nonisolated func waitUntilExecutionStarted(timeoutSeconds: TimeInterval = 2.0) async throws {
        try await waiterLatch.wait(
            key: "exec",
            description: "等待执行请求进入挂起",
            timeoutSeconds: timeoutSeconds
        )
    }

    func resumeHeldExecution(with result: Result<DeletionExecutionResult, Error>) {
        guard let continuation = execContinuation else { return }
        execContinuation = nil
        continuation.resume(with: result)
    }

    func cancelPending() {
        heldPreflightManifestIDs.removeAll()
        shouldHoldAuthorization = false
        shouldHoldExecution = false
        waiterLatch.cancelAllWaiters()

        let pConts = preflightContinuations.values
        preflightContinuations.removeAll()
        pConts.forEach { $0.resume(throwing: CancellationError()) }

        if let aCont = authContinuation {
            authContinuation = nil
            aCont.resume(throwing: CancellationError())
        }

        if let eCont = execContinuation {
            execContinuation = nil
            eCont.resume(throwing: CancellationError())
        }
    }

    func evaluateLatestCancellationCheck() -> Bool? {
        latestCancellationCheck?()
    }

    func revokedAuthorizationIDs() -> [UUID] {
        revokedIDs
    }

    func executionCallCount() -> Int {
        execCount
    }

    func staticPreflight(manifest: OperationManifest) async throws -> StaticPreflightReport {
        preflightCounts[manifest.id, default: 0] += 1
        if heldPreflightManifestIDs.remove(manifest.id) != nil {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                preflightContinuations[manifest.id] = continuation
                waiterLatch.signal(key: Self.preflightKey(for: manifest.id))
            }
        }
        return StaticPreflightReport(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            validatedItemCount: manifest.items.count,
            highestRiskLevel: manifest.items.map(\.riskLevel).max()
        )
    }

    func issueAuthorization(manifest: OperationManifest, confirmation: RiskConfirmation) async throws -> DeletionAuthorization {
        if shouldHoldAuthorization {
            shouldHoldAuthorization = false
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                authContinuation = continuation
                waiterLatch.signal(key: "auth")
            }
        }
        if let fixedAuthorization {
            return fixedAuthorization
        }
        return DeletionAuthorization(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            authorizedItemIDs: Set(manifest.items.map(\.id)),
            confirmation: confirmation,
            issuedAt: confirmation.confirmedAt,
            expiresAt: confirmation.confirmedAt.addingTimeInterval(300)
        )
    }

    func revokeAuthorization(authorizationID: UUID, reason: String) async {
        revokedIDs.append(authorizationID)
    }

    func execute(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        cancellationCheck: (@Sendable () -> Bool)?
    ) async throws -> DeletionExecutionResult {
        execCount += 1
        latestCancellationCheck = cancellationCheck
        if shouldHoldExecution {
            shouldHoldExecution = false
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                execContinuation = continuation
                waiterLatch.signal(key: "exec")
            }
        }
        throw SpaceGuardError.cancelled
    }

    func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
        throw SpaceGuardError.cancelled
    }
}

/// 候选清理、OTA 回滚、事务预览、部分失败口径与冲突安全不覆盖撤销的端到端验收测试。
final class CleanFlowTests: XCTestCase {
    private static let testHome = "/Users/alice"
    private static let baseDate = Date(timeIntervalSince1970: 1_730_000_000)

    private var tempRootURL: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardCleanFlowTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempRootURL = dir
    }

    override func tearDownWithError() throws {
        if let root = tempRootURL {
            try? FileManager.default.removeItem(at: root)
        }
        tempRootURL = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. 风险禁选、类别筛选与默认安全勾选

    @MainActor
    func testUncertainCandidateCannotBeSelectedOrCountedInPreview() throws {
        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)
        let engine = try makeWindowCandidateEngine()
        func row(name: String, fileID: UInt64, estimate: Int64, uncertain: Bool) -> CleanCandidateItem {
            let path = "\(Self.testHome)/Library/Caches/com.example/\(name)"
            let classification = engine.classify(RuleObservation(
                path: path, verifiedPath: path, fileType: .regularFile, permission: .accessible,
                coverage: .complete, residency: .local, regeneration: .confirmedRegenerable, ownership: .confirmedExclusive
            ))
            XCTAssertEqual(classification.disposition, .candidate)
            return CleanCandidateItem(
                candidate: DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: fileID), canonicalPath: path,
                    resolvedPath: path, fileType: .regularFile, logicalBytes: estimate,
                    estimatedReclaimableBytes: estimate, riskLevel: .r1, isSelected: true, isUncertaintyFlagged: uncertain
                ),
                classification: classification,
                denylist: denylist
            )
        }
        let uncertain = row(name: "uncertain.bin", fileID: 2871, estimate: 8192, uncertain: true)
        let eligible = row(name: "eligible.bin", fileID: 2872, estimate: 512, uncertain: false)
        XCTAssertFalse(uncertain.isSelectable)
        XCTAssertFalse(uncertain.isSelected)
        XCTAssertEqual(uncertain.effectiveRisk, .r1)
        XCTAssertTrue(uncertain.selectionDisabledReason?.contains("证据不足") == true)

        let onlyUncertain = CleanViewModel(items: [uncertain])
        XCTAssertFalse(onlyUncertain.setSelection(true, for: uncertain.id))
        XCTAssertFalse(onlyUncertain.canPrepareTransaction)
        XCTAssertEqual(onlyUncertain.selectedCount, 0)
        XCTAssertEqual(onlyUncertain.selectedEstimatedReclaimableBytes, 0)
        XCTAssertTrue(try onlyUncertain.buildManifest(denylist: denylist).items.isEmpty)

        let mixed = CleanViewModel(items: [uncertain, eligible])
        XCTAssertFalse(mixed.setSelection(true, for: uncertain.id))
        XCTAssertTrue(mixed.canPrepareTransaction)
        let manifest = try mixed.buildManifest(denylist: denylist)
        XCTAssertEqual(mixed.selectedCount, 1)
        XCTAssertEqual(mixed.selectedItems.map(\.id), [eligible.id])
        XCTAssertEqual(mixed.selectedEstimatedReclaimableBytes, 512)
        XCTAssertEqual(manifest.items.map(\.id), [eligible.id])
        XCTAssertEqual(manifest.estimatedReclaimableBytes, 512)
    }

    @MainActor
    func testRiskDisabledReasonsAndConservativeDefaultSelection() throws {
        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)

        let rulesPayload: [String: Any] = [
            "schemaVersion": 1,
            "packVersion": "1.0.0",
            "rules": [
                [
                    "id": "rule.cache.app",
                    "schemaVersion": 1,
                    "packVersion": "1.0.0",
                    "title_i18n": ["zh-Hans": "应用缓存", "en": "App Cache"],
                    "notes_i18n": ["zh-Hans": "可安全重建", "en": "Safely regenerable"],
                    "category": "cache",
                    "risk": "R1",
                    "regenerable": true,
                    "defaultSelected": true,
                    "match": [
                        "path": "~/Library/Caches/com.example",
                        "scope": "children",
                        "entryType": "regularFile"
                    ]
                ],
                [
                    "id": "rule.userdata.export",
                    "schemaVersion": 1,
                    "packVersion": "1.0.0",
                    "title_i18n": ["zh-Hans": "导出备份", "en": "Export Backup"],
                    "notes_i18n": ["zh-Hans": "用户数据谨慎清理", "en": "User data caution"],
                    "category": "userData",
                    "risk": "R2",
                    "regenerable": false,
                    "defaultSelected": false,
                    "match": [
                        "path": "~/Documents/Exports",
                        "scope": "children",
                        "entryType": "regularFile"
                    ]
                ]
            ]
        ]
        let rulesJSON = try JSONSerialization.data(withJSONObject: rulesPayload, options: [.sortedKeys])
        let pack = try RulePackParser.parse(rulesJSON, source: .builtIn)
        let engine = try RuleEngine(packs: [pack], homeDirectory: Self.testHome)

        // (a) R1 合法缓存（默认选中）
        let r1Path = "\(Self.testHome)/Library/Caches/com.example/item.bin"
        let r1Class = engine.classify(RuleObservation(
            path: r1Path,
            verifiedPath: r1Path,
            fileType: .regularFile,
            permission: .accessible,
            coverage: .complete,
            residency: .local,
            regeneration: .confirmedRegenerable,
            ownership: .confirmedExclusive
        ))
        let r1Item = CleanCandidateItem(
            candidate: DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: 1),
                canonicalPath: r1Path,
                resolvedPath: r1Path,
                fileType: .regularFile,
                logicalBytes: 2048,
                estimatedReclaimableBytes: 2048,
                modifiedAt: Self.baseDate,
                riskLevel: .r1,
                ruleID: "rule.cache.app",
                isSelected: true
            ),
            classification: r1Class,
            denylist: denylist,
            ruleTitle: "应用缓存"
        )

        // (b) R2 用户数据（可手动选，但默认绝不选中）
        let r2Path = "\(Self.testHome)/Documents/Exports/archive.zip"
        let r2Class = engine.classify(RuleObservation(
            path: r2Path,
            verifiedPath: r2Path,
            fileType: .regularFile,
            permission: .accessible,
            coverage: .complete,
            residency: .local,
            regeneration: .notRegenerable,
            ownership: .confirmedExclusive
        ))
        let r2Item = CleanCandidateItem(
            candidate: DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: 2),
                canonicalPath: r2Path,
                resolvedPath: r2Path,
                fileType: .regularFile,
                logicalBytes: 4096,
                estimatedReclaimableBytes: 4096,
                modifiedAt: Self.baseDate,
                riskLevel: .r2,
                ruleID: "rule.userdata.export",
                isSelected: true
            ),
            classification: r2Class,
            denylist: denylist,
            ruleTitle: "导出备份"
        )

        // (c) Denylist 受保护路径 (/System 与 ~/.ssh)
        let sysPath = "/System/Library/CoreServices/boot.efi"
        let sysClass = engine.classify(RuleObservation(
            path: sysPath,
            verifiedPath: sysPath,
            fileType: .regularFile,
            permission: .sipProtected,
            coverage: .complete,
            residency: .local,
            regeneration: .notRegenerable,
            ownership: .shared
        ))
        let sysItem = CleanCandidateItem(
            candidate: DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: 3),
                canonicalPath: sysPath,
                fileType: .regularFile,
                logicalBytes: 512,
                riskLevel: .r0,
                isSelected: true
            ),
            classification: sysClass,
            denylist: denylist
        )

        let sshPath = "\(Self.testHome)/.ssh/id_ed25519"
        let sshClass = engine.classify(RuleObservation(
            path: sshPath,
            verifiedPath: sshPath,
            fileType: .regularFile,
            permission: .accessible,
            coverage: .complete,
            residency: .local,
            regeneration: .notRegenerable,
            ownership: .confirmedExclusive
        ))
        let sshItem = CleanCandidateItem(
            candidate: DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: 4),
                canonicalPath: sshPath,
                fileType: .regularFile,
                logicalBytes: 256,
                riskLevel: .r1,
                isSelected: true
            ),
            classification: sshClass,
            denylist: denylist
        )

        // (d) 零身份未确认条目
        let zeroIDItem = CleanCandidateItem(
            candidate: DeletionCandidate(
                identity: FileIdentity(volumeID: 0, fileID: 0),
                canonicalPath: "\(Self.testHome)/Library/Caches/com.example/zero.bin",
                resolvedPath: "\(Self.testHome)/Library/Caches/com.example/zero.bin",
                fileType: .regularFile,
                logicalBytes: 1024,
                riskLevel: .r1,
                ruleID: "rule.cache.app",
                isSelected: true
            ),
            classification: r1Class,
            denylist: denylist
        )

        // (e) R4 只读条目
        let r4Item = CleanCandidateItem(
            candidate: DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: 5),
                canonicalPath: "\(Self.testHome)/Library/Caches/com.example/pinned.bin",
                resolvedPath: "\(Self.testHome)/Library/Caches/com.example/pinned.bin",
                fileType: .regularFile,
                logicalBytes: 1024,
                riskLevel: .r4,
                ruleID: "rule.cache.app",
                isSelected: true
            ),
            classification: r1Class,
            denylist: denylist
        )

        // (f) R0 只读事实条目（绝不能被 R1 规则抬升为可删）
        let r0Path = "\(Self.testHome)/Library/Caches/com.example/readonly-fact.bin"
        let r0Item = CleanCandidateItem(
            candidate: DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: 6),
                canonicalPath: r0Path,
                resolvedPath: r0Path,
                fileType: .regularFile,
                logicalBytes: 512,
                riskLevel: .r0,
                ruleID: "rule.cache.app",
                isSelected: true
            ),
            classification: r1Class,
            denylist: denylist
        )

        let viewModel = CleanViewModel(items: [r1Item, r2Item, sysItem, sshItem, zeroIDItem, r4Item, r0Item])

        XCTAssertTrue(r1Item.isSelectable)
        XCTAssertTrue(r1Item.isSelected)
        XCTAssertTrue(r2Item.isSelectable)
        XCTAssertFalse(r2Item.isSelected, "R2 默认不得选中")

        XCTAssertFalse(sysItem.isSelectable)
        XCTAssertEqual(sysItem.effectiveRisk, .r4)
        XCTAssertNotNil(sysItem.selectionDisabledReason)

        XCTAssertFalse(sshItem.isSelectable)
        XCTAssertEqual(sshItem.effectiveRisk, .r4)
        XCTAssertTrue(sshItem.selectionDisabledReason?.contains("SSH") == true)

        XCTAssertFalse(zeroIDItem.isSelectable)
        XCTAssertTrue(zeroIDItem.selectionDisabledReason?.contains("身份") == true)

        XCTAssertFalse(r4Item.isSelectable)
        XCTAssertTrue(r4Item.selectionDisabledReason?.contains("R4") == true)

        XCTAssertFalse(r0Item.isSelectable)
        XCTAssertEqual(r0Item.effectiveRisk, .r0)
        XCTAssertTrue(r0Item.selectionDisabledReason?.contains("R0") == true)

        // 尝试强制勾选禁选条目，必须全部被拦截
        XCTAssertFalse(viewModel.setSelection(true, for: sysItem.id))
        XCTAssertFalse(viewModel.setSelection(true, for: sshItem.id))
        XCTAssertFalse(viewModel.setSelection(true, for: zeroIDItem.id))
        XCTAssertFalse(viewModel.setSelection(true, for: r4Item.id))
        XCTAssertFalse(viewModel.setSelection(true, for: r0Item.id))
        XCTAssertEqual(viewModel.selectedItems.map(\.id), [r1Item.id])

        // 类别筛选校验
        viewModel.selectedCategory = .userData
        XCTAssertEqual(viewModel.filteredItems.map(\.id), [r2Item.id])
        viewModel.selectedCategory = nil
        XCTAssertEqual(viewModel.filteredItems.count, 7)
    }

    // MARK: - 2. OTA 版本展示与真实 OTAManagerActor 一键回滚

    @MainActor
    func testOTAVersionDisplayAndRollbackViaCleanViewModel() async throws {
        let root = try XCTUnwrap(tempRootURL)
        let archiveURL = root.appendingPathComponent("ota-archive.json")
        let signingKey = Curve25519.Signing.PrivateKey()

        let baselineJSON = try JSONSerialization.data(
            withJSONObject: ["schemaVersion": 1, "packVersion": "0.9.0", "rules": []],
            options: [.sortedKeys]
        )
        let baselinePack = try RulePackParser.parse(baselineJSON, source: .builtIn)
        let localPack = try RulePackParser.parse(baselineJSON, source: .local)

        let payloadV1 = try makeSignedOTAPayload(
            version: "1.0.0",
            signingKey: signingKey,
            now: Self.baseDate,
            rulePath: "~/Library/Caches/com.ota.v1"
        )
        let payloadV2 = try makeSignedOTAPayload(
            version: "1.1.0",
            signingKey: signingKey,
            now: Self.baseDate.addingTimeInterval(60),
            rulePath: "~/Library/Caches/com.ota.v2"
        )

        let fetcher = MockOTAFetcher(payload: payloadV1)
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: Self.testHome,
            publicKey: signingKey.publicKey,
            builtinPack: baselinePack,
            localPack: localPack,
            fetcher: fetcher,
            clock: { Self.baseDate.addingTimeInterval(120) }
        )
        _ = try await manager.applyUpdate()
        await fetcher.setPayload(payloadV2)
        _ = try await manager.applyUpdate()

        let viewModel = CleanViewModel(otaController: OTAManagerAdapter(manager: manager))
        await viewModel.refreshOTAStatus()
        XCTAssertEqual(viewModel.otaStatus.activeVersion, "1.1.0")
        XCTAssertEqual(viewModel.otaStatus.rollbackVersions, ["1.0.0", "1.1.0"])

        await viewModel.rollbackOTAToPrevious()
        XCTAssertNil(viewModel.lastErrorMessage)
        XCTAssertEqual(viewModel.otaStatus.activeVersion, "1.0.0")
        let managerActive = await manager.activeOTAVersion()
        XCTAssertEqual(managerActive, "1.0.0")
    }

    // MARK: - 3. #22 开发工程缺失显示未启用与就绪只读不自动选中

    @MainActor
    func testDevDiscoverySectionUnavailableAndLoadedBehavior() throws {
        let missingVM = CleanViewModel()
        if case let .unavailable(reason) = missingVM.devSectionState {
            XCTAssertFalse(reason.isEmpty)
        } else {
            XCTFail("未接入 #22 时应处于 .unavailable 状态")
        }

        let devBase = "\(Self.testHome)/Projects"
        let rustRoot = "\(devBase)/demo-rust"
        let oldDate = Self.baseDate.addingTimeInterval(-20 * 86_400)
        func makeEntry(_ path: String, id: UInt64, type: FileEntryType = .directory, allocated: Int64 = 4096) -> DevObservedEntry {
            DevObservedEntry(
                node: FileNode(
                    name: URL(fileURLWithPath: path).lastPathComponent,
                    path: path,
                    identity: FileIdentity(volumeID: 20, fileID: id),
                    fileType: type,
                    size: SizeMetrics(logicalBytes: 128, allocatedBytes: allocated, estimatedReclaimableBytes: allocated),
                    timestamps: TimestampSet(modifiedAt: oldDate, accessedAt: oldDate, firstSeenAt: Self.baseDate),
                    lastSeenAt: Self.baseDate,
                    permissionState: .accessible
                ),
                verifiedPath: path,
                residency: .local,
                blockSharing: .mayShare
            )
        }
        let snapshot = DevScanSnapshot(
            rootPath: devBase,
            rootIdentity: FileIdentity(volumeID: 20, fileID: 1),
            completedAt: Self.baseDate,
            coverage: .complete,
            entries: [
                makeEntry(devBase, id: 1),
                makeEntry(rustRoot, id: 2),
                makeEntry("\(rustRoot)/Cargo.toml", id: 3, type: .regularFile),
                makeEntry("\(rustRoot)/target", id: 4, allocated: 8_000_000),
                makeEntry("\(rustRoot)/target/debug", id: 5),
                makeEntry("\(rustRoot)/target/debug/.fingerprint", id: 6),
                makeEntry("\(rustRoot)/target/debug/.fingerprint/pkg-hash", id: 7)
            ]
        )
        let runtime = [
            DevRuntimeEvidence(
                projectPath: rustRoot,
                projectIdentity: FileIdentity(volumeID: 20, fileID: 2),
                observedAt: Self.baseDate,
                buildActivity: .inactive,
                gitRegistration: .noRepository,
                cleanliness: .clean,
                commitRetention: .retained
            )
        ]
        let discovery = try DevDiscovery(homeDirectory: Self.testHome)
        let report = try discovery.discover(snapshot, runtime: runtime, now: Self.baseDate)
        XCTAssertEqual(report.candidates.count, 1)
        XCTAssertFalse(report.candidates[0].defaultSelected)

        let loadedVM = CleanViewModel(devSectionState: .loaded(report))
        XCTAssertTrue(loadedVM.selectedItems.isEmpty, "#22 工程候选不得自动混入可删清单")
        XCTAssertFalse(loadedVM.canPrepareTransaction)
    }

    // MARK: - 4. 事务预览与用户取消（零执行）

    @MainActor
    func testTransactionPreviewAndUserCancellationProducesZeroSideEffects() async throws {
        let env = try makeOpsEnvironment()
        let path = "\(Self.testHome)/Library/Caches/com.example/cancel-me.bin"
        env.fs.putFile(path: path, fileID: 101, size: 1024, modifiedAt: Self.baseDate)

        let manifest = try ManifestBuilder.build(
            from: [
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: 101),
                    canonicalPath: path,
                    resolvedPath: path,
                    fileType: .regularFile,
                    logicalBytes: 1024,
                    estimatedReclaimableBytes: 1024,
                    modifiedAt: Self.baseDate,
                    riskLevel: .r1,
                    ruleID: "rule.cache",
                    isSelected: true
                )
            ],
            denylist: env.denylist,
            createdAt: Self.baseDate
        )

        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })
        await opsVM.beginPreview(for: manifest)
        guard case .previewing = opsVM.phase else {
            XCTFail("应进入 previewing 阶段")
            return
        }

        await opsVM.cancelPreview()
        guard case let .cancelled(cancelledID) = opsVM.phase else {
            XCTFail("应进入 cancelled 阶段")
            return
        }
        XCTAssertEqual(cancelledID, manifest.id)
        XCTAssertEqual(env.fs.trashCallCount, 0)
        XCTAssertTrue(env.fs.exists(at: path))
        XCTAssertTrue(opsVM.history.isEmpty)

        try await env.close()
    }

    // MARK: - 5 & 6. 分层确认、部分失败、空间口径分离与未知不显示为 0

    @MainActor
    func testTieredRiskConfirmationPartialFailureAndUnknownMetrics() async throws {
        XCTAssertEqual(SpaceMetricFormatter.formatBytes(nil), "未知")
        XCTAssertEqual(SpaceMetricFormatter.formatSignedDelta(nil), "未知")
        XCTAssertEqual(SpaceMetricFormatter.formatSignedDelta(0), "0 B")

        let env = try makeOpsEnvironment(capacitySequence: [nil, nil])
        let okPath = "\(Self.testHome)/Library/Caches/com.example/ok.bin"
        let driftPath = "\(Self.testHome)/Documents/important-r3.dat"
        env.fs.putFile(path: okPath, fileID: 201, size: 2048, modifiedAt: Self.baseDate)
        env.fs.putFile(path: driftPath, fileID: 202, size: 4096, modifiedAt: Self.baseDate)

        let manifest = try ManifestBuilder.build(
            from: [
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: 201),
                    canonicalPath: okPath,
                    resolvedPath: okPath,
                    fileType: .regularFile,
                    logicalBytes: 2048,
                    estimatedReclaimableBytes: 2048,
                    modifiedAt: Self.baseDate,
                    riskLevel: .r1,
                    ruleID: "rule.cache",
                    isSelected: true
                ),
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: 202),
                    canonicalPath: driftPath,
                    resolvedPath: driftPath,
                    fileType: .regularFile,
                    logicalBytes: 4096,
                    estimatedReclaimableBytes: nil,
                    modifiedAt: Self.baseDate,
                    riskLevel: .r3,
                    ruleID: "rule.userdata",
                    isSelected: true
                )
            ],
            denylist: env.denylist,
            createdAt: Self.baseDate
        )
        XCTAssertNil(manifest.estimatedReclaimableBytes, "任一条目估算未知时总估算必须保持 nil")

        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })
        await opsVM.beginPreview(for: manifest)

        // 缺少 R2/R3 确认时禁止执行
        opsVM.confirmationDraft.isR1Confirmed = true
        XCTAssertFalse(opsVM.canConfirmAndExecute)
        let blockedResult = await opsVM.confirmAndExecute()
        XCTAssertNil(blockedResult)
        XCTAssertNotNil(opsVM.errorMessage)

        // 补齐 R2 + R3 原因，但在执行前模拟第 2 项发生 TOCTOU 大小漂移导致部分失败
        opsVM.confirmationDraft.isR2ExplicitlyConfirmed = true
        opsVM.confirmationDraft.isR3ExtraConfirmed = true
        opsVM.confirmationDraft.r3ConfirmationReason = "用户确认测试 R3 二次校验"
        XCTAssertTrue(opsVM.canConfirmAndExecute)
        env.fs.mutateSize(path: driftPath, newSize: 8192)

        let rawSummary = await opsVM.confirmAndExecute()
        let summary = try XCTUnwrap(rawSummary)
        XCTAssertEqual(summary.status, .partiallyCompleted)
        XCTAssertNil(summary.estimatedReclaimableBytes)
        XCTAssertNil(summary.observedVolumeDeltaBytes)
        XCTAssertEqual(SpaceMetricFormatter.formatBytes(summary.estimatedReclaimableBytes), "未知")
        XCTAssertEqual(SpaceMetricFormatter.formatSignedDelta(summary.observedVolumeDeltaBytes), "未知")

        let okOutcome = summary.outcomes.first(where: { $0.itemID == manifest.items[0].id })
        let driftOutcome = summary.outcomes.first(where: { $0.itemID == manifest.items[1].id })
        XCTAssertEqual(okOutcome?.status, .completed)
        XCTAssertEqual(driftOutcome?.status, .toctouMismatch)
        XCTAssertFalse(env.fs.exists(at: okPath))
        XCTAssertTrue(env.fs.exists(at: driftPath))

        try await env.close()
    }

    // MARK: - 7. 冲突安全不覆盖撤销

    @MainActor
    func testNonOverwritingUndoRejectsOccupiedPathAndSucceedsWhenClear() async throws {
        let env = try makeOpsEnvironment(capacitySequence: [5_000, 6_024])
        let filePath = "\(Self.testHome)/Library/Caches/com.example/undo-target.bin"
        env.fs.putFile(path: filePath, fileID: 301, size: 1024, modifiedAt: Self.baseDate)

        let manifest = try ManifestBuilder.build(
            from: [
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: 301),
                    canonicalPath: filePath,
                    resolvedPath: filePath,
                    fileType: .regularFile,
                    logicalBytes: 1024,
                    estimatedReclaimableBytes: 1024,
                    modifiedAt: Self.baseDate,
                    riskLevel: .r1,
                    ruleID: "rule.cache",
                    isSelected: true
                )
            ],
            denylist: env.denylist,
            createdAt: Self.baseDate
        )

        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })
        await opsVM.beginPreview(for: manifest)
        opsVM.confirmationDraft.isR1Confirmed = true
        let rawSummary = await opsVM.confirmAndExecute()
        let summary = try XCTUnwrap(rawSummary)
        XCTAssertEqual(summary.status, .completed)
        XCTAssertEqual(summary.observedVolumeDeltaBytes, 1024)
        XCTAssertFalse(env.fs.exists(at: filePath))

        let itemID = manifest.items[0].id
        // 原路径被新文件占用（fileID 999）：必须拒绝撤销且保留占用文件不被覆盖
        env.fs.putFile(path: filePath, fileID: 999, size: 64, modifiedAt: Self.baseDate)
        let conflictUndoOK = await opsVM.undoItem(operationID: summary.id, itemID: itemID)
        XCTAssertFalse(conflictUndoOK)
        XCTAssertEqual(env.fs.entry(at: filePath)?.identity.fileID, 999)
        XCTAssertNotNil(opsVM.history.first?.undoErrorByItemID[itemID])
        XCTAssertEqual(opsVM.history.first?.outcomes.first?.status, .completed)

        // 移除占位冲突文件后再次撤销（通过新建空闲测试路径验证可成功还原）：
        // 由于 InMemoryFileSystem 仅在测试里移除冲突占位，使用同 fs 重新还原原条目
        _ = try env.fs.moveToTrash(verifiedPath: filePath)
        let cleanUndoOK = await opsVM.undoItem(operationID: summary.id, itemID: itemID)
        XCTAssertTrue(cleanUndoOK)
        XCTAssertEqual(env.fs.entry(at: filePath)?.identity.fileID, 301)
        XCTAssertEqual(opsVM.history.first?.outcomes.first?.status, .restored)
        XCTAssertNil(opsVM.history.first?.undoErrorByItemID[itemID])

        try await env.close()
    }

    @MainActor
    func testCleanScopedRouteAndThreeSampleModesMountWithoutRequiringFullDiskAccess() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let checker = FDAChecker(
            probe: StaticFDAProbe(outcome: .unknown),
            openURLHandler: { _ in XCTFail("离屏清理页不得尝试打开系统设置") }
        )
        XCTAssertTrue(checker.hasCoverageGap)
        let state = AppShellState(selectedDestination: .clean, localization: localization, fdaChecker: checker)
        let ruleVM = SelectedDirectoryRuleScanViewModel()
        let devVM = SelectedDirectoryDevDiscoveryViewModel()

        for language in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(language)
            let root = NSHostingView(rootView: MainWindowView(shellState: state))
            root.frame = NSRect(x: 0, y: 0, width: 1_040, height: 780)
            root.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(root.fittingSize.height, 0)
            XCTAssertNil(root.window)

            let disclosure = language == .en
                ? "Full Disk Access is not required. Every mode reads only the local folder you explicitly choose and confirm; anything outside your selection remains unknown."
                : "无需开启「完全磁盘访问权限」。所有模式均仅读取你显式选择并允许的本机目录；未选择或不可读的范围保持未知。"
            for section in CleanHostSection.allCases {
                let page = CleanHostPage(
                    fdaChecker: checker,
                    localization: localization,
                    initialSection: section,
                    ruleScanViewModel: ruleVM,
                    devDiscoveryViewModel: devVM
                )
                XCTAssertEqual(page.scopedAccessDisclosure, disclosure)
                let host = NSHostingView(rootView: page)
                host.frame = root.frame
                host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.fittingSize.height, 0)
                XCTAssertNil(host.window)
            }
        }
    }

    // MARK: - 8. SwiftUI 视图 NSHostingView 挂载布局烟雾测试

    @MainActor
    func testCleanAndOpsViewsHostCleanlyInNSHostingView() async throws {
        let env = try makeOpsEnvironment()
        let cleanVM = CleanViewModel()
        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })

        let cleanHost = NSHostingView(rootView: CleanCandidateListView(viewModel: cleanVM))
        cleanHost.frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        cleanHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(cleanHost.fittingSize.height, 0)

        let opsHost = NSHostingView(rootView: OpsCenterView(viewModel: opsVM))
        opsHost.frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        opsHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(opsHost.fittingSize.height, 0)

        try await env.close()
    }

    // MARK: - 9. 异步预检与执行身份隔离、乱序返回与取消归属（纯内存可控顺序替身，零文件操作）

    @MainActor
    func testOutOfOrderStaticPreflightDoesNotOverwriteNewerPreview() async throws {
        let controller = ControlledTransactionService()
        let opsVM = OpsCenterViewModel(service: controller, clock: { Self.baseDate })
        let manifestA = try makeSampleManifest(fileName: "a.bin", fileID: 901)
        let manifestB = try makeSampleManifest(fileName: "b.bin", fileID: 902)

        await controller.holdNextPreflight(for: manifestA.id)
        let taskA = Task { await opsVM.beginPreview(for: manifestA) }
        defer {
            taskA.cancel()
            Task { await controller.cancelPending() }
        }
        try await controller.waitUntilPreflightStarted(for: manifestA.id)

        guard case let .preparingPreview(preparingID, _) = opsVM.phase else {
            XCTFail("挂起期间应处于 .preparingPreview 状态")
            return
        }
        XCTAssertEqual(preparingID, manifestA.id)

        let okB = await opsVM.beginPreview(for: manifestB)
        XCTAssertTrue(okB)
        guard case let .previewing(activeManifest, _) = opsVM.phase else {
            XCTFail("B 预检完成后应进入 B 的 .previewing")
            return
        }
        XCTAssertEqual(activeManifest.id, manifestB.id)

        // 放行过时的 A 预检（抛出失败），不得覆盖 B 的 .previewing 或污染 errorMessage
        await controller.resumeHeldPreflight(
            for: manifestA.id,
            result: .failure(SpaceGuardError.storageError(reason: "过时预检失败"))
        )
        let okA = await taskA.value
        XCTAssertFalse(okA)
        guard case let .previewing(stillManifest, _) = opsVM.phase else {
            XCTFail("过时 A 返回后不得覆盖 B 的 .previewing")
            return
        }
        XCTAssertEqual(stillManifest.id, manifestB.id)
        XCTAssertNil(opsVM.errorMessage)
    }

    @MainActor
    func testCancellingWhilePreparingPreviewIgnoresLatePreflightCompletion() async throws {
        let controller = ControlledTransactionService()
        let opsVM = OpsCenterViewModel(service: controller, clock: { Self.baseDate })
        let manifestA = try makeSampleManifest(fileName: "cancel-prep.bin", fileID: 903)

        await controller.holdNextPreflight(for: manifestA.id)
        let taskA = Task { await opsVM.beginPreview(for: manifestA) }
        defer {
            taskA.cancel()
            Task { await controller.cancelPending() }
        }
        try await controller.waitUntilPreflightStarted(for: manifestA.id)

        await opsVM.cancelPreview()
        XCTAssertEqual(opsVM.phase, .cancelled(manifestA.id))

        let lateReport = StaticPreflightReport(
            manifestID: manifestA.id,
            manifestFingerprint: manifestA.fingerprint,
            validatedItemCount: 1,
            highestRiskLevel: .r1
        )
        await controller.resumeHeldPreflight(for: manifestA.id, result: .success(lateReport))
        let okA = await taskA.value
        XCTAssertFalse(okA)
        XCTAssertEqual(opsVM.phase, .cancelled(manifestA.id))
    }

    @MainActor
    func testBeginPreviewRejectedDuringExecutionAndCancellationBoundToExecutionID() async throws {
        let controller = ControlledTransactionService()
        let opsVM = OpsCenterViewModel(service: controller, clock: { Self.baseDate })
        let manifestA = try makeSampleManifest(fileName: "exec-a.bin", fileID: 904)
        let manifestB = try makeSampleManifest(fileName: "exec-b.bin", fileID: 905)

        _ = await opsVM.beginPreview(for: manifestA)
        opsVM.confirmationDraft.isR1Confirmed = true
        let authA = DeletionAuthorization(
            manifestID: manifestA.id,
            manifestFingerprint: manifestA.fingerprint,
            authorizedItemIDs: Set(manifestA.items.map(\.id)),
            confirmation: RiskConfirmation(manifest: manifestA, isR1Confirmed: true),
            issuedAt: Self.baseDate,
            expiresAt: Self.baseDate.addingTimeInterval(300)
        )
        await controller.setFixedAuthorization(authA)
        await controller.holdNextExecution()

        let execTask = Task { await opsVM.confirmAndExecute() }
        defer {
            execTask.cancel()
            Task { await controller.cancelPending() }
        }
        try await controller.waitUntilExecutionStarted()

        guard case let .executing(executingManifestID, executionID) = opsVM.phase else {
            XCTFail("执行期间应处于 .executing 状态")
            return
        }
        XCTAssertEqual(executingManifestID, manifestA.id)

        // 执行中拒绝新预检且绝不触发 B 预检或重置 A 的取消状态
        let previewBStarted = await opsVM.beginPreview(for: manifestB)
        XCTAssertFalse(previewBStarted)
        XCTAssertEqual(opsVM.phase, .executing(manifestID: manifestA.id, executionID: executionID))
        let preflightCountB = await controller.preflightCount(for: manifestB.id)
        XCTAssertEqual(preflightCountB, 0)
        let checkBeforeCancel = await controller.evaluateLatestCancellationCheck()
        XCTAssertEqual(checkBeforeCancel, false)

        // 传入不匹配的 executionID 不得取消当前执行
        await opsVM.cancelActiveExecution(executionID: UUID())
        let checkAfterMismatch = await controller.evaluateLatestCancellationCheck()
        XCTAssertEqual(checkAfterMismatch, false)
        let revokedBeforeMatch = await controller.revokedAuthorizationIDs()
        XCTAssertTrue(revokedBeforeMatch.isEmpty)

        // 传入匹配的 executionID 才精确置位 A 的取消标志并撤销 authA
        await opsVM.cancelActiveExecution(executionID: executionID)
        let checkAfterMatch = await controller.evaluateLatestCancellationCheck()
        XCTAssertEqual(checkAfterMatch, true)
        let revokedAfterMatch = await controller.revokedAuthorizationIDs()
        XCTAssertEqual(revokedAfterMatch, [authA.id])

        await controller.resumeHeldExecution(with: .failure(SpaceGuardError.cancelled))
        let summary = await execTask.value
        XCTAssertNil(summary)
        XCTAssertEqual(opsVM.phase, .cancelled(manifestA.id))
    }

    @MainActor
    func testCancellingDuringAuthorizationRevokesTokenAndSkipsExecution() async throws {
        let controller = ControlledTransactionService()
        let opsVM = OpsCenterViewModel(service: controller, clock: { Self.baseDate })
        let manifestA = try makeSampleManifest(fileName: "auth-cancel.bin", fileID: 906)

        _ = await opsVM.beginPreview(for: manifestA)
        opsVM.confirmationDraft.isR1Confirmed = true
        let authA = DeletionAuthorization(
            manifestID: manifestA.id,
            manifestFingerprint: manifestA.fingerprint,
            authorizedItemIDs: Set(manifestA.items.map(\.id)),
            confirmation: RiskConfirmation(manifest: manifestA, isR1Confirmed: true),
            issuedAt: Self.baseDate,
            expiresAt: Self.baseDate.addingTimeInterval(300)
        )
        await controller.holdNextAuthorization()

        let execTask = Task { await opsVM.confirmAndExecute() }
        defer {
            execTask.cancel()
            Task { await controller.cancelPending() }
        }
        try await controller.waitUntilAuthorizationStarted()

        await opsVM.cancelActiveExecution()
        await controller.resumeHeldAuthorization(with: .success(authA))

        let summary = await execTask.value
        XCTAssertNil(summary)
        XCTAssertEqual(opsVM.phase, .cancelled(manifestA.id))
        let execCount = await controller.executionCallCount()
        XCTAssertEqual(execCount, 0)
        let revoked = await controller.revokedAuthorizationIDs()
        XCTAssertEqual(revoked, [authA.id])
    }

    @MainActor
    func testCancelActiveExecutionTracksObservableCancellingStateAndIgnoresStaleExecutionID() async throws {
        let controller = ControlledTransactionService()
        let opsVM = OpsCenterViewModel(service: controller, clock: { Self.baseDate })
        let manifestA = try makeSampleManifest(fileName: "auth-cancel-state-a.bin", fileID: 907)
        let manifestB = try makeSampleManifest(fileName: "auth-cancel-state-b.bin", fileID: 908)

        _ = await opsVM.beginPreview(for: manifestA)
        opsVM.confirmationDraft.isR1Confirmed = true
        let authA = DeletionAuthorization(
            manifestID: manifestA.id,
            manifestFingerprint: manifestA.fingerprint,
            authorizedItemIDs: Set(manifestA.items.map(\.id)),
            confirmation: RiskConfirmation(manifest: manifestA, isR1Confirmed: true),
            issuedAt: Self.baseDate,
            expiresAt: Self.baseDate.addingTimeInterval(300)
        )
        await controller.holdNextAuthorization()

        let execTaskA = Task { await opsVM.confirmAndExecute() }
        defer {
            execTaskA.cancel()
            Task { await controller.cancelPending() }
        }
        try await controller.waitUntilAuthorizationStarted()

        guard case let .executing(executingManifestID, activeExecutionID) = opsVM.phase else {
            XCTFail("应处于 .executing 阶段，实际为：\(opsVM.phase)")
            await controller.resumeHeldAuthorization(with: .success(authA))
            _ = await execTaskA.value
            return
        }
        XCTAssertEqual(executingManifestID, manifestA.id)
        XCTAssertFalse(opsVM.isCancellingExecution)

        // 过时或无关的 executionID 绝不能置位中止态
        await opsVM.cancelActiveExecution(executionID: UUID())
        XCTAssertFalse(opsVM.isCancellingExecution)

        // 匹配当前 executionID 的中止请求立即置位可观测中止态
        await opsVM.cancelActiveExecution(executionID: activeExecutionID)
        XCTAssertTrue(opsVM.isCancellingExecution)

        await controller.resumeHeldAuthorization(with: .success(authA))
        let summaryA = await execTaskA.value
        XCTAssertNil(summaryA)
        XCTAssertEqual(opsVM.phase, .cancelled(manifestA.id))
        XCTAssertFalse(opsVM.isCancellingExecution)

        // 下一轮新执行不应继承上一轮的中止状态
        _ = await opsVM.beginPreview(for: manifestB)
        opsVM.confirmationDraft.isR1Confirmed = true
        let authB = DeletionAuthorization(
            manifestID: manifestB.id,
            manifestFingerprint: manifestB.fingerprint,
            authorizedItemIDs: Set(manifestB.items.map(\.id)),
            confirmation: RiskConfirmation(manifest: manifestB, isR1Confirmed: true),
            issuedAt: Self.baseDate,
            expiresAt: Self.baseDate.addingTimeInterval(300)
        )
        await controller.holdNextAuthorization()

        let execTaskB = Task { await opsVM.confirmAndExecute() }
        defer {
            execTaskB.cancel()
            Task { await controller.cancelPending() }
        }
        try await controller.waitUntilAuthorizationStarted()
        XCTAssertFalse(opsVM.isCancellingExecution)
        await controller.resumeHeldAuthorization(with: .success(authB))
        let summaryB = await execTaskB.value
        XCTAssertNil(summaryB)
        if case .previewing(let previewedManifest, _) = opsVM.phase {
            XCTAssertEqual(previewedManifest.id, manifestB.id)
        } else {
            XCTFail("未主动中止的执行失败后应回到 .previewing，实际为：\(opsVM.phase)")
        }
        XCTAssertFalse(opsVM.isCancellingExecution)
    }

    private func makeSampleManifest(fileName: String, fileID: UInt64) throws -> OperationManifest {
        let path = "\(Self.testHome)/Library/Caches/com.example/\(fileName)"
        return try ManifestBuilder.build(
            from: [
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: fileID),
                    canonicalPath: path,
                    resolvedPath: path,
                    fileType: .regularFile,
                    logicalBytes: 1024,
                    estimatedReclaimableBytes: 1024,
                    modifiedAt: Self.baseDate,
                    riskLevel: .r1,
                    ruleID: "rule.cache",
                    isSelected: true
                )
            ],
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            createdAt: Self.baseDate
        )
    }

    // MARK: - 测试辅助构造

    private struct OpsTestEnvironment {
        let databaseURL: URL
        let fs: InMemoryFileSystem
        let denylist: HardcodedDenylist
        let executor: DeletionExecutorActor
        let undoExecutor: UndoExecutorActor
        let service: DeletionTransactionService

        func close() async throws {
            try await executor.close()
            try await undoExecutor.close()
        }
    }

    private func makeOpsEnvironment(capacitySequence: [Int64?] = [10_000, 10_000]) throws -> OpsTestEnvironment {
        let root = try XCTUnwrap(tempRootURL)
        let dbURL = root.appendingPathComponent("feature-ledger-\(UUID().uuidString).sqlite")
        let fs = InMemoryFileSystem()
        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)
        let authority = AuthorizationAuthority()
        let probe = InMemoryProbe(fs: fs)
        let clock: @Sendable () -> Date = { Self.baseDate }

        let executor = try DeletionExecutorActor(
            databaseURL: dbURL,
            authority: authority,
            preflightVerifier: PreflightVerifier(clock: clock),
            probe: probe,
            trashAdapter: InMemoryTrashAdapter(fs: fs),
            capacityMeasurer: SequenceCapacityMeasurer(values: capacitySequence),
            denylist: denylist,
            clock: clock
        )
        let undoExecutor = try UndoExecutorActor(
            databaseURL: dbURL,
            restoreAdapter: InMemoryUndoRestoreAdapter(fs: fs),
            probe: probe,
            destinationChecker: InMemoryUndoDestinationChecker(fs: fs),
            denylist: denylist,
            clock: clock
        )
        let service = DeletionTransactionService(
            authority: authority,
            preflightVerifier: PreflightVerifier(clock: clock),
            executor: executor,
            undoExecutor: undoExecutor,
            denylist: denylist,
            clock: clock
        )
        return OpsTestEnvironment(
            databaseURL: dbURL,
            fs: fs,
            denylist: denylist,
            executor: executor,
            undoExecutor: undoExecutor,
            service: service
        )
    }

    private func makeSignedOTAPayload(
        version: String,
        signingKey: Curve25519.Signing.PrivateKey,
        now: Date,
        rulePath: String
    ) throws -> OTAFetchPayload {
        let rulesObject: [String: Any] = [
            "schemaVersion": 1,
            "packVersion": version,
            "rules": [
                [
                    "id": "ota.rule.\(version)",
                    "schemaVersion": 1,
                    "packVersion": version,
                    "title_i18n": ["zh-Hans": "OTA 规则 \(version)", "en": "OTA Rule \(version)"],
                    "notes_i18n": ["zh-Hans": "测试规则", "en": "Test rule"],
                    "category": "cache",
                    "risk": "R1",
                    "regenerable": true,
                    "defaultSelected": true,
                    "match": [
                        "path": rulePath,
                        "scope": "children",
                        "entryType": "regularFile"
                    ]
                ]
            ]
        ]
        let rulesData = try JSONSerialization.data(withJSONObject: rulesObject, options: [.sortedKeys])
        let shaHex = SHA256.hash(data: rulesData).map { String(format: "%02x", $0) }.joined()
        let manifest = OTAManifest(
            schemaVersion: 1,
            packVersion: version,
            publishedAt: now,
            expiresAt: now.addingTimeInterval(3600),
            rulesSHA256: shaHex
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        let signatureData = try signingKey.signature(for: manifestData)
        return OTAFetchPayload(
            manifestData: manifestData,
            rulesData: rulesData,
            signatureData: signatureData
        )
    }

    // MARK: - 10. #67 本进程 AX 离屏实窗强制控件事件验证清理预览、分层确认与不覆盖撤销

    private func makeTieredThreeItemManifest(in env: OpsTestEnvironment) throws -> (
        manifest: OperationManifest,
        r1Path: String,
        r2Path: String,
        r3Path: String
    ) {
        let r1Path = "\(Self.testHome)/Library/Caches/com.example/ok-r1.bin"
        let r2Path = "\(Self.testHome)/Documents/Exports/ok-r2.bin"
        let r3Path = "\(Self.testHome)/Documents/Vault/drift-r3.dat"
        env.fs.putFile(path: r1Path, fileID: 601, size: 2048, modifiedAt: Self.baseDate)
        env.fs.putFile(path: r2Path, fileID: 602, size: 1024, modifiedAt: Self.baseDate)
        env.fs.putFile(path: r3Path, fileID: 603, size: 4096, modifiedAt: Self.baseDate)

        let manifest = try ManifestBuilder.build(
            from: [
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: 601),
                    canonicalPath: r1Path, resolvedPath: r1Path, fileType: .regularFile,
                    logicalBytes: 2048, estimatedReclaimableBytes: 2048, modifiedAt: Self.baseDate,
                    riskLevel: .r1, ruleID: "rule.r1", isSelected: true
                ),
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: 602),
                    canonicalPath: r2Path, resolvedPath: r2Path, fileType: .regularFile,
                    logicalBytes: 1024, estimatedReclaimableBytes: 1024, modifiedAt: Self.baseDate,
                    riskLevel: .r2, ruleID: "rule.r2", isSelected: true
                ),
                DeletionCandidate(
                    identity: FileIdentity(volumeID: 10, fileID: 603),
                    canonicalPath: r3Path, resolvedPath: r3Path, fileType: .regularFile,
                    logicalBytes: 4096, estimatedReclaimableBytes: nil, modifiedAt: Self.baseDate,
                    riskLevel: .r3, ruleID: "rule.r3", isSelected: true
                )
            ],
            denylist: env.denylist,
            createdAt: Self.baseDate
        )
        return (manifest, r1Path, r2Path, r3Path)
    }

    private static func loadPersistedOperation(id: UUID, from databaseURL: URL) async throws -> StoredOperation? {
        let reader = try FeatureLedger(databaseURL: databaseURL)
        let stored = try await reader.operation(id: id)
        try await reader.close()
        return stored
    }

    @MainActor
    private static var didFinishAppLaunching = false

    @MainActor
    private func ensureAppReadyForWindowEvents() {
        let app = NSApplication.shared
        if !Self.didFinishAppLaunching && !app.isRunning {
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
            Self.didFinishAppLaunching = true
        }
    }

    @MainActor
    private func mountRealCleanWindow<Content: View>(
        rootView: Content,
        width: CGFloat = 960,
        minHeight: CGFloat = 1100
    ) -> NSWindow {
        ensureAppReadyForWindowEvents()
        let offscreenOrigin = NSPoint(x: -10_000, y: -10_000)
        let window = NSWindow(
            contentRect: NSRect(origin: offscreenOrigin, size: NSSize(width: width, height: minHeight)),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "SpaceGuard-CleanFlow-\(UUID().uuidString)"
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: rootView)
        window.contentView = host
        window.layoutIfNeeded()
        let targetHeight = max(minHeight, host.fittingSize.height + 80)
        window.setContentSize(NSSize(width: width, height: targetHeight))
        window.setFrameOrigin(offscreenOrigin)
        // 保持离屏透明且不抢焦点，仅用于让 macOS 26 向本进程 AXUIElementCreateApplication(getpid()) 暴露完整 SwiftUI 控件树
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        return window
    }

    @MainActor
    private func pumpCleanWindow(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
    }

    @MainActor
    private func pumpUntil(timeout: TimeInterval = 2.0, window: NSWindow, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            await Task.yield()
            pumpCleanWindow(window)
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    @MainActor
    private func findSelfAXWindow(for window: NSWindow) -> AXUIElement? {
        let selfApp = AXUIElementCreateApplication(getpid())
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(selfApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else {
            return nil
        }
        return axWindows.first { element in
            var titleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success else {
                return false
            }
            return (titleRef as? String) == window.title
        }
    }

    private enum AXReadFailure: Error, Equatable {
        case axError(AXError, attribute: String)
        case invalidType(attribute: String, actual: String)
    }

    private func axAttributeResult(_ name: String, of element: AXUIElement) -> Result<CFTypeRef, AXReadFailure> {
        var valueRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &valueRef)
        guard status == .success, let valueRef else {
            return .failure(.axError(status, attribute: name))
        }
        return .success(valueRef)
    }

    private func axAttribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        try? axAttributeResult(name, of: element).get()
    }

    @MainActor
    private func collectAXUIElements(in window: NSWindow) -> [AXUIElement] {
        guard let axWindow = findSelfAXWindow(for: window) else {
            return []
        }
        var results: [AXUIElement] = []
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth < 40 else { return }
            results.append(element)
            if let children = axAttribute(kAXChildrenAttribute, of: element) as? [AXUIElement] {
                for child in children {
                    walk(child, depth: depth + 1)
                }
            }
        }
        walk(axWindow, depth: 0)
        return results
    }

    private func axRole(of element: AXUIElement) -> String {
        axAttribute(kAXRoleAttribute, of: element) as? String ?? ""
    }

    private func axDisplayText(of element: AXUIElement) -> String {
        let title = (axAttribute(kAXTitleAttribute, of: element) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty {
            return title
        }
        return (axAttribute(kAXDescriptionAttribute, of: element) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func axFrame(of element: AXUIElement) -> CGRect {
        var origin = CGPoint.zero
        var size = CGSize.zero
        if let posRef = axAttribute(kAXPositionAttribute, of: element),
           CFGetTypeID(posRef) == AXValueGetTypeID() {
            AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
        }
        if let sizeRef = axAttribute(kAXSizeAttribute, of: element),
           CFGetTypeID(sizeRef) == AXValueGetTypeID() {
            AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: origin, size: size)
    }

    private func sortedAXElements(_ elements: [AXUIElement]) -> [AXUIElement] {
        // AXPosition 以左上角为原点且 Y 向下递增，按从上到下、从左到右排序以对齐页面视觉顺序
        elements.sorted { lhs, rhs in
            let lf = axFrame(of: lhs)
            let rf = axFrame(of: rhs)
            if abs(lf.minY - rf.minY) > 4 {
                return lf.minY < rf.minY
            }
            return lf.minX < rf.minX
        }
    }

    @MainActor
    private func findAXButtons(in window: NSWindow, titled: String? = nil) -> [AXUIElement] {
        let matches = collectAXUIElements(in: window).filter { element in
            guard axRole(of: element) == kAXButtonRole else { return false }
            if let titled {
                return axDisplayText(of: element) == titled
            }
            return true
        }
        return sortedAXElements(matches)
    }

    @MainActor
    private func findAXCheckboxes(in window: NSWindow, containing textFragment: String? = nil) -> [AXUIElement] {
        let matches = collectAXUIElements(in: window).filter { element in
            guard axRole(of: element) == kAXCheckBoxRole else { return false }
            if let textFragment {
                return axDisplayText(of: element).contains(textFragment)
            }
            return true
        }
        return sortedAXElements(matches)
    }

    private func readAXEnabled(_ element: AXUIElement) -> Result<Bool, AXReadFailure> {
        switch axAttributeResult(kAXEnabledAttribute, of: element) {
        case let .failure(error):
            return .failure(error)
        case let .success(value):
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return .success(CFBooleanGetValue((value as! CFBoolean)))
            }
            if let boolVal = value as? Bool {
                return .success(boolVal)
            }
            return .failure(.invalidType(attribute: kAXEnabledAttribute, actual: String(describing: type(of: value))))
        }
    }

    private func readAXCheckboxChecked(_ element: AXUIElement) -> Result<Bool, AXReadFailure> {
        switch axAttributeResult(kAXValueAttribute, of: element) {
        case let .failure(error):
            return .failure(error)
        case let .success(value):
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return .success(CFBooleanGetValue((value as! CFBoolean)))
            }
            if let boolVal = value as? Bool {
                return .success(boolVal)
            }
            if let number = value as? NSNumber {
                let intValue = number.intValue
                if intValue == 0 || intValue == 1 {
                    return .success(intValue == 1)
                }
            }
            return .failure(.invalidType(attribute: kAXValueAttribute, actual: String(describing: type(of: value))))
        }
    }

    /// 失败时返回 nil 而非 false，确保 XCTAssertEqual(..., false) 绝不把读取失败误判为「已禁用 / 未勾选」。
    private func isAXEnabled(_ element: AXUIElement) -> Bool? {
        try? readAXEnabled(element).get()
    }

    /// 失败时返回 nil 而非 false，确保 XCTAssertEqual(..., false) 绝不把读取失败误判为「未勾选」。
    private func isAXCheckboxChecked(_ element: AXUIElement) -> Bool? {
        try? readAXCheckboxChecked(element).get()
    }

    private static func validateAXPressOutcome(
        preEnabled: Result<Bool, AXReadFailure>,
        status: AXError,
        postEnabled: Result<Bool, AXReadFailure>,
        expectEnabled: Bool
    ) -> String? {
        if expectEnabled {
            guard case .success(true) = preEnabled else {
                return "期望控件启用，但点击前读取状态为: \(preEnabled)"
            }
            guard status == .success else {
                return "启用控件 AXUIElementPerformAction(kAXPressAction) 失败: \(status.rawValue)"
            }
            return nil
        }
        guard case .success(false) = preEnabled else {
            return "期望控件禁用，但点击前读取状态为: \(preEnabled)"
        }
        let allowedRefusal: Set<AXError> = [.success, .actionUnsupported, .cannotComplete]
        guard allowedRefusal.contains(status) else {
            return "禁用控件 AXUIElementPerformAction(kAXPressAction) 返回非预期错误: \(status.rawValue)"
        }
        guard case .success(false) = postEnabled else {
            return "禁用控件尝试点击后复读状态未确认保持禁用: \(postEnabled)"
        }
        return nil
    }

    @MainActor
    private func pressAXControl(
        _ element: AXUIElement,
        expectEnabled: Bool = true,
        in window: NSWindow,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let preEnabled = readAXEnabled(element)
        let status = AXUIElementPerformAction(element, kAXPressAction as CFString)
        pumpCleanWindow(window)
        let postEnabled: Result<Bool, AXReadFailure> = expectEnabled ? preEnabled : readAXEnabled(element)
        if let errorMessage = Self.validateAXPressOutcome(
            preEnabled: preEnabled,
            status: status,
            postEnabled: postEnabled,
            expectEnabled: expectEnabled
        ) {
            XCTFail(errorMessage, file: file, line: line)
        }
    }

    @MainActor
    private func findAXTextField(placeholder: String, in window: NSWindow) -> AXUIElement? {
        collectAXUIElements(in: window).first { element in
            guard axRole(of: element) == kAXTextFieldRole else { return false }
            return (axAttribute(kAXPlaceholderValueAttribute, of: element) as? String) == placeholder
        }
    }

    @MainActor
    private func findNSTextField(placeholder: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.placeholderString == placeholder {
            return field
        }
        for subview in view.subviews {
            if let match = findNSTextField(placeholder: placeholder, in: subview) {
                return match
            }
        }
        return nil
    }

    @MainActor
    private func setReasonText(_ text: String, placeholder: String, in window: NSWindow) throws {
        // 先通过本进程 AX 确认输入框真实可发现，再走 AppKit fieldEditor / controlTextDidChange 通知路径同步 SwiftUI 绑定
        _ = try XCTUnwrap(findAXTextField(placeholder: placeholder, in: window))
        if let root = window.contentView, let field = findNSTextField(placeholder: placeholder, in: root) {
            if window.makeFirstResponder(field),
               let editor = window.fieldEditor(true, for: field) as? NSTextView {
                editor.string = text
                editor.didChangeText()
            } else {
                field.stringValue = text
                if let delegate = field.delegate {
                    delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
                }
            }
            pumpCleanWindow(window)
            return
        }
        let axField = try XCTUnwrap(findAXTextField(placeholder: placeholder, in: window))
        _ = AXUIElementSetAttributeValue(axField, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let status = AXUIElementSetAttributeValue(axField, kAXValueAttribute as CFString, text as CFTypeRef)
        XCTAssertEqual(status, .success, "AXUIElementSetAttributeValue(kAXValueAttribute) 失败: \(status.rawValue)")
        pumpCleanWindow(window)
    }

    private func requireAXElements(
        _ elements: [AXUIElement],
        expectedCount: Int,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [AXUIElement]? {
        guard elements.count == expectedCount else {
            let summary = elements.map { "\(axDisplayText(of: $0))[\(axRole(of: $0))]" }.joined(separator: ", ")
            XCTFail("期望找到 \(expectedCount) 个\(label)，实际找到 \(elements.count) 个: [\(summary)]", file: file, line: line)
            return nil
        }
        return elements
    }

    @MainActor
    private func makeWindowCandidateEngine() throws -> RuleEngine {
        let rulesPayload: [String: Any] = [
            "schemaVersion": 1,
            "packVersion": "1.0.0",
            "rules": [
                [
                    "id": "rule.r1.cache",
                    "schemaVersion": 1,
                    "packVersion": "1.0.0",
                    "title_i18n": ["zh-Hans": "应用缓存", "en": "App Cache"],
                    "notes_i18n": ["zh-Hans": "可安全重建", "en": "Safely regenerable"],
                    "category": "cache",
                    "risk": "R1",
                    "regenerable": true,
                    "defaultSelected": true,
                    "match": [
                        "path": "~/Library/Caches/com.example",
                        "scope": "children",
                        "entryType": "regularFile"
                    ]
                ],
                [
                    "id": "rule.r2.export",
                    "schemaVersion": 1,
                    "packVersion": "1.0.0",
                    "title_i18n": ["zh-Hans": "导出备份", "en": "Export Backup"],
                    "notes_i18n": ["zh-Hans": "用户数据谨慎清理", "en": "User data caution"],
                    "category": "userData",
                    "risk": "R2",
                    "regenerable": false,
                    "defaultSelected": false,
                    "match": [
                        "path": "~/Documents/Exports",
                        "scope": "children",
                        "entryType": "regularFile"
                    ]
                ],
                [
                    "id": "rule.r3.vault",
                    "schemaVersion": 1,
                    "packVersion": "1.0.0",
                    "title_i18n": ["zh-Hans": "高影响数据", "en": "High Impact Data"],
                    "notes_i18n": ["zh-Hans": "高影响数据需二次确认", "en": "High impact"],
                    "category": "userData",
                    "risk": "R3",
                    "regenerable": false,
                    "defaultSelected": false,
                    "match": [
                        "path": "~/Documents/Vault",
                        "scope": "children",
                        "entryType": "regularFile"
                    ]
                ],
                [
                    "id": "rule.r0.readonly",
                    "schemaVersion": 1,
                    "packVersion": "1.0.0",
                    "title_i18n": ["zh-Hans": "只读日志", "en": "Read-only Log"],
                    "notes_i18n": ["zh-Hans": "仅只读展示", "en": "Read-only"],
                    "category": "maintenance",
                    "risk": "R0",
                    "regenerable": false,
                    "defaultSelected": false,
                    "match": [
                        "path": "~/Library/Logs",
                        "scope": "children",
                        "entryType": "regularFile"
                    ]
                ]
            ]
        ]
        let rulesJSON = try JSONSerialization.data(withJSONObject: rulesPayload, options: [.sortedKeys])
        let pack = try RulePackParser.parse(rulesJSON, source: .builtIn)
        return try RuleEngine(packs: [pack], homeDirectory: Self.testHome)
    }

    @MainActor
    func testRealWindowCleanListBlocksProtectedItemsAndPreviewsManifestInOpsWindow() async throws {
        let denylist = HardcodedDenylist(homeDirectory: Self.testHome)
        let engine = try makeWindowCandidateEngine()

        func makeItem(
            idNumber: UInt64,
            path: String,
            size: Int64,
            estimated: Int64?,
            risk: RiskLevel,
            ruleID: String?,
            ruleTitle: String?,
            isSelected: Bool,
            permission: PermissionState = .accessible,
            regeneration: RuleRegeneration = .notRegenerable,
            ownership: RuleOwnership = .confirmedExclusive
        ) -> CleanCandidateItem {
            let classification = engine.classify(RuleObservation(
                path: path,
                verifiedPath: path,
                fileType: .regularFile,
                permission: permission,
                coverage: .complete,
                residency: .local,
                regeneration: regeneration,
                ownership: ownership
            ))
            let candidate = DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: idNumber),
                canonicalPath: path,
                resolvedPath: path,
                fileType: .regularFile,
                logicalBytes: size,
                estimatedReclaimableBytes: estimated,
                modifiedAt: Self.baseDate,
                riskLevel: risk,
                ruleID: ruleID,
                isSelected: isSelected
            )
            return CleanCandidateItem(
                candidate: candidate,
                classification: classification,
                denylist: denylist,
                ruleTitle: ruleTitle
            )
        }

        let r1Item = makeItem(
            idNumber: 501, path: "\(Self.testHome)/Library/Caches/com.example/r1.bin",
            size: 2048, estimated: 2048, risk: .r1, ruleID: "rule.r1.cache", ruleTitle: "应用缓存",
            isSelected: true, regeneration: .confirmedRegenerable
        )
        let r2Item = makeItem(
            idNumber: 502, path: "\(Self.testHome)/Documents/Exports/r2.zip",
            size: 4096, estimated: 4096, risk: .r2, ruleID: "rule.r2.export", ruleTitle: "导出备份",
            isSelected: false
        )
        let r3Item = makeItem(
            idNumber: 503, path: "\(Self.testHome)/Documents/Vault/r3.dat",
            size: 8192, estimated: nil, risk: .r3, ruleID: "rule.r3.vault", ruleTitle: "高影响数据",
            isSelected: false
        )
        let r0Item = makeItem(
            idNumber: 504, path: "\(Self.testHome)/Library/Logs/readonly.log",
            size: 1024, estimated: nil, risk: .r0, ruleID: "rule.r0.readonly", ruleTitle: "只读日志",
            isSelected: true
        )
        let r4Item = makeItem(
            idNumber: 505, path: "/System/Library/CoreServices/protected.bin",
            size: 512, estimated: nil, risk: .r4, ruleID: nil, ruleTitle: "系统保护项",
            isSelected: true, permission: .sipProtected, ownership: .shared
        )
        let sshPath = "\(Self.testHome)/.ssh/id_ed25519"
        let sshItem = makeItem(
            idNumber: 506, path: sshPath,
            size: 256, estimated: nil, risk: .r1, ruleID: nil, ruleTitle: "SSH 私钥",
            isSelected: true
        )

        let cleanVM = CleanViewModel(items: [r1Item, r2Item, r3Item, r0Item, r4Item, sshItem])
        var capturedManifest: OperationManifest?
        let cleanWindow = mountRealCleanWindow(
            rootView: CleanCandidateListView(viewModel: cleanVM) { manifest in
                capturedManifest = manifest
            }
        )
        defer {
            cleanWindow.orderOut(nil)
            cleanWindow.close()
        }

        XCTAssertGreaterThan(cleanWindow.contentView?.fittingSize.height ?? 0, 0)
        XCTAssertFalse(cleanWindow.isKeyWindow || cleanWindow.isMainWindow)
        XCTAssertEqual(cleanWindow.alphaValue, 0)

        // 强制断言 6 个候选 Checkbox 真实存在；对 R0/R4/Denylist 禁用开关尝试触发绝不勾选
        guard let checkboxes = requireAXElements(findAXCheckboxes(in: cleanWindow), expectedCount: 6, label: "候选 CheckBox") else {
            return
        }
        XCTAssertEqual(isAXEnabled(checkboxes[0]), true)
        XCTAssertEqual(isAXCheckboxChecked(checkboxes[0]), true)
        XCTAssertEqual(isAXEnabled(checkboxes[1]), true)
        XCTAssertEqual(isAXCheckboxChecked(checkboxes[1]), false)
        XCTAssertEqual(isAXEnabled(checkboxes[2]), true)
        XCTAssertEqual(isAXCheckboxChecked(checkboxes[2]), false)

        for (index, blocked) in zip(3...5, [r0Item, r4Item, sshItem]) {
            XCTAssertFalse(blocked.isSelectable)
            XCTAssertNotNil(blocked.selectionDisabledReason)
            XCTAssertEqual(isAXEnabled(checkboxes[index]), false)
            XCTAssertEqual(isAXCheckboxChecked(checkboxes[index]), false)
            pressAXControl(checkboxes[index], expectEnabled: false, in: cleanWindow)
            XCTAssertEqual(isAXCheckboxChecked(checkboxes[index]), false)
            XCTAssertEqual(cleanVM.selectedCount, 1)
        }

        // 按精确文案定位「默认安全勾选」「全部取消」「进入事务预览」
        guard let defaultSelectButton = findAXButtons(in: cleanWindow, titled: "默认安全勾选").first,
              let clearAllButton = findAXButtons(in: cleanWindow, titled: "全部取消").first,
              let prepareButton = findAXButtons(in: cleanWindow, titled: "进入事务预览").first else {
            XCTFail("未能在进程内无障碍树中定位「默认安全勾选」「全部取消」「进入事务预览」按钮")
            return
        }

        // 触发「全部取消」→「进入事务预览」禁用且点击不触发回调
        pressAXControl(clearAllButton, in: cleanWindow)
        XCTAssertEqual(cleanVM.selectedCount, 0)
        XCTAssertEqual(isAXEnabled(prepareButton), false)
        pressAXControl(prepareButton, expectEnabled: false, in: cleanWindow)
        XCTAssertNil(capturedManifest)

        // 触发「默认安全勾选」→ 重新勾选 R1 并启用预览按钮
        pressAXControl(defaultSelectButton, in: cleanWindow)
        XCTAssertEqual(cleanVM.selectedCount, 1)
        XCTAssertEqual(isAXEnabled(prepareButton), true)

        // 触发 R2 与 R3 checkbox（总估算因 R3 未知而保持 nil），然后点击「进入事务预览」
        pressAXControl(checkboxes[1], in: cleanWindow)
        pressAXControl(checkboxes[2], in: cleanWindow)
        XCTAssertEqual(isAXCheckboxChecked(checkboxes[1]), true)
        XCTAssertEqual(isAXCheckboxChecked(checkboxes[2]), true)
        XCTAssertEqual(cleanVM.selectedCount, 3)
        XCTAssertNil(cleanVM.selectedEstimatedReclaimableBytes)

        pressAXControl(prepareButton, in: cleanWindow)
        let manifest = try XCTUnwrap(capturedManifest, "触发「进入事务预览」按钮必须触发清单回调")
        XCTAssertEqual(
            Set(manifest.items.map(\.canonicalPath)),
            Set([r1Item.canonicalPath, r2Item.canonicalPath, r3Item.canonicalPath])
        )
        XCTAssertFalse(manifest.items.contains {
            $0.canonicalPath == r0Item.canonicalPath || $0.canonicalPath == r4Item.canonicalPath || $0.canonicalPath == sshPath
        })

        // 将捕获清单送入挂载于真实 NSWindow 的 OpsCenterView 执行预览，并验证渲染出分层确认控件
        let env = try makeOpsEnvironment()
        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })
        let opsWindow = mountRealCleanWindow(rootView: OpsCenterView(viewModel: opsVM))
        defer {
            opsWindow.orderOut(nil)
            opsWindow.close()
        }
        XCTAssertFalse(opsWindow.isKeyWindow || opsWindow.isMainWindow)
        XCTAssertEqual(opsWindow.alphaValue, 0)

        let started = await opsVM.beginPreview(for: manifest)
        XCTAssertTrue(started)
        pumpCleanWindow(opsWindow)

        guard case let .previewing(previewed, report) = opsVM.phase else {
            XCTFail("实窗预览后应进入 .previewing 阶段")
            try await env.close()
            return
        }
        XCTAssertEqual(previewed.id, manifest.id)
        XCTAssertEqual(report.validatedItemCount, 3)
        XCTAssertEqual(findAXCheckboxes(in: opsWindow).count, 3)
        XCTAssertNotNil(findAXTextField(placeholder: "请填写 R3 二次确认原因（必填）", in: opsWindow))
        try await env.close()
    }

    @MainActor
    func testRealWindowTieredConfirmationPartialFailureSQLiteAndNonOverwritingUndo() async throws {
        let env = try makeOpsEnvironment(capacitySequence: [10_000, 12_048])
        let fixture = try makeTieredThreeItemManifest(in: env)
        let manifest = fixture.manifest
        let r1Path = fixture.r1Path
        let r2Path = fixture.r2Path
        let r3Path = fixture.r3Path

        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })
        let opsWindow = mountRealCleanWindow(rootView: OpsCenterView(viewModel: opsVM))
        defer {
            opsWindow.orderOut(nil)
            opsWindow.close()
        }
        XCTAssertFalse(opsWindow.isKeyWindow || opsWindow.isMainWindow)
        XCTAssertEqual(opsWindow.alphaValue, 0)

        _ = await opsVM.beginPreview(for: manifest)
        pumpCleanWindow(opsWindow)

        guard let r1Checkbox = findAXCheckboxes(in: opsWindow, containing: "R1").first,
              let r2Checkbox = findAXCheckboxes(in: opsWindow, containing: "R2").first,
              let r3Checkbox = findAXCheckboxes(in: opsWindow, containing: "R3").first,
              let confirmButton = findAXButtons(in: opsWindow, titled: "确认并移入废纸篓").first else {
            XCTFail("未能在 OpsCenterView 实窗无障碍树中定位 R1/R2/R3 确认复选框或「确认并移入废纸篓」按钮")
            try await env.close()
            return
        }

        // 逐级通过进程内无障碍控件事件验证分层确认门禁
        XCTAssertEqual(isAXEnabled(confirmButton), false)
        pressAXControl(confirmButton, expectEnabled: false, in: opsWindow)
        if case .previewing = opsVM.phase {} else { XCTFail("未确认时点击确认按钮不得离开 .previewing") }

        pressAXControl(r1Checkbox, in: opsWindow)
        XCTAssertTrue(opsVM.confirmationDraft.isR1Confirmed)
        XCTAssertEqual(isAXEnabled(confirmButton), false)

        pressAXControl(r2Checkbox, in: opsWindow)
        XCTAssertTrue(opsVM.confirmationDraft.isR2ExplicitlyConfirmed)
        XCTAssertEqual(isAXEnabled(confirmButton), false)

        pressAXControl(r3Checkbox, in: opsWindow)
        XCTAssertTrue(opsVM.confirmationDraft.isR3ExtraConfirmed)
        XCTAssertEqual(isAXEnabled(confirmButton), false)

        try setReasonText("   ", placeholder: "请填写 R3 二次确认原因（必填）", in: opsWindow)
        XCTAssertEqual(opsVM.confirmationDraft.r3ConfirmationReason, "   ")
        XCTAssertEqual(isAXEnabled(confirmButton), false)
        pressAXControl(confirmButton, expectEnabled: false, in: opsWindow)
        if case .previewing = opsVM.phase {} else { XCTFail("R3 原因仅空格时点击确认按钮不得离开 .previewing") }

        try setReasonText("实窗验收 R3 二次确认", placeholder: "请填写 R3 二次确认原因（必填）", in: opsWindow)
        XCTAssertEqual(opsVM.confirmationDraft.r3ConfirmationReason, "实窗验收 R3 二次确认")
        XCTAssertEqual(isAXEnabled(confirmButton), true)

        // 执行前制造 R3 的 TOCTOU 大小漂移，并触发「确认并移入废纸篓」按钮执行
        env.fs.mutateSize(path: r3Path, newSize: 8192)
        pressAXControl(confirmButton, in: opsWindow)
        let finishedReached = await pumpUntil(window: opsWindow) {
            if case .finished = opsVM.phase { return true }
            return false
        }
        XCTAssertTrue(finishedReached, "phase=\(opsVM.phase) err=\(String(describing: opsVM.errorMessage))")

        guard case let .finished(summary) = opsVM.phase else {
            XCTFail("执行结束后应进入 .finished 阶段")
            try await env.close()
            return
        }
        XCTAssertEqual(summary.status, .partiallyCompleted)
        XCTAssertNil(summary.estimatedReclaimableBytes)
        XCTAssertEqual(summary.observedVolumeDeltaBytes, 2048)

        let r1Item = manifest.items[0]
        let r2Item = manifest.items[1]
        let r3Item = manifest.items[2]
        XCTAssertEqual(summary.outcomes.first(where: { $0.itemID == r1Item.id })?.status, .completed)
        XCTAssertEqual(summary.outcomes.first(where: { $0.itemID == r2Item.id })?.status, .completed)
        XCTAssertEqual(summary.outcomes.first(where: { $0.itemID == r3Item.id })?.status, .toctouMismatch)
        XCTAssertFalse(env.fs.exists(at: r1Path))
        XCTAssertFalse(env.fs.exists(at: r2Path))
        XCTAssertTrue(env.fs.exists(at: r3Path))

        // 验证临时 SQLite 跨连接持久化读回部分失败账本记录
        let persistedPartial = try await Self.loadPersistedOperation(id: manifest.id, from: env.databaseURL)
        XCTAssertEqual(persistedPartial?.status, .partiallyCompleted)
        XCTAssertEqual(persistedPartial?.outcomes.first(where: { $0.itemID == r3Item.id })?.status, .toctouMismatch)

        // 仅 R1/R2 展示 2 个「安全撤销」按钮，R3 不展示
        guard let undoButtonsBefore = requireAXElements(findAXButtons(in: opsWindow, titled: "安全撤销"), expectedCount: 2, label: "初始安全撤销按钮") else {
            try await env.close()
            return
        }

        // 原路径放置占坑冲突文件，触发第一个「安全撤销」按钮：必须拒绝且保留占坑文件
        env.fs.putFile(path: r1Path, fileID: 8888, size: 64, modifiedAt: Self.baseDate)
        pressAXControl(undoButtonsBefore[0], in: opsWindow)
        let conflictErrorShown = await pumpUntil(window: opsWindow) {
            opsVM.history.first?.undoErrorByItemID[r1Item.id] != nil
        }
        XCTAssertTrue(conflictErrorShown)
        XCTAssertEqual(env.fs.entry(at: r1Path)?.identity.fileID, 8888)
        XCTAssertEqual(opsVM.history.first?.outcomes.first(where: { $0.itemID == r1Item.id })?.status, .completed)
        XCTAssertEqual(findAXButtons(in: opsWindow, titled: "安全撤销").count, 2)

        // 移走占坑文件后再次触发第一个「安全撤销」按钮：还原原始 R1，「安全撤销」按钮降为 1，且 SQLite 状态更新为 .restored
        _ = try env.fs.moveToTrash(verifiedPath: r1Path)
        guard let undoButtonsRetry = requireAXElements(findAXButtons(in: opsWindow, titled: "安全撤销"), expectedCount: 2, label: "重试安全撤销按钮") else {
            try await env.close()
            return
        }
        pressAXControl(undoButtonsRetry[0], in: opsWindow)
        let restoredShown = await pumpUntil(window: opsWindow) {
            opsVM.history.first?.outcomes.first(where: { $0.itemID == r1Item.id })?.status == .restored
        }
        XCTAssertTrue(restoredShown)
        XCTAssertEqual(env.fs.entry(at: r1Path)?.identity.fileID, 601)
        XCTAssertNil(opsVM.history.first?.undoErrorByItemID[r1Item.id])
        XCTAssertEqual(findAXButtons(in: opsWindow, titled: "安全撤销").count, 1)

        let persistedRestored = try await Self.loadPersistedOperation(id: manifest.id, from: env.databaseURL)
        XCTAssertEqual(persistedRestored?.outcomes.first(where: { $0.itemID == r1Item.id })?.status, .restored)

        try await env.close()
    }

    @MainActor
    func testRealWindowCancelDuringAuthorizationSkipsExecutorAndRevokesToken() async throws {
        let controller = ControlledTransactionService()
        let opsVM = OpsCenterViewModel(service: controller, clock: { Self.baseDate })
        let opsWindow = mountRealCleanWindow(rootView: OpsCenterView(viewModel: opsVM))
        defer {
            opsWindow.orderOut(nil)
            opsWindow.close()
        }
        XCTAssertFalse(opsWindow.isKeyWindow || opsWindow.isMainWindow)
        XCTAssertEqual(opsWindow.alphaValue, 0)

        let manifest = try makeSampleManifest(fileName: "window-auth-cancel.bin", fileID: 701)
        _ = await opsVM.beginPreview(for: manifest)
        pumpCleanWindow(opsWindow)

        guard let r1Checkbox = findAXCheckboxes(in: opsWindow, containing: "R1").first,
              let confirmButton = findAXButtons(in: opsWindow, titled: "确认并移入废纸篓").first else {
            XCTFail("未能在授权取消实窗中定位 R1 确认复选框或「确认并移入废纸篓」按钮")
            return
        }
        pressAXControl(r1Checkbox, in: opsWindow)
        XCTAssertEqual(isAXEnabled(confirmButton), true)

        let auth = DeletionAuthorization(
            manifestID: manifest.id,
            manifestFingerprint: manifest.fingerprint,
            authorizedItemIDs: Set(manifest.items.map(\.id)),
            confirmation: RiskConfirmation(manifest: manifest, isR1Confirmed: true),
            issuedAt: Self.baseDate,
            expiresAt: Self.baseDate.addingTimeInterval(300)
        )
        await controller.holdNextAuthorization()

        // 触发「确认并移入废纸篓」进入授权挂起
        defer { Task { await controller.cancelPending() } }
        pressAXControl(confirmButton, in: opsWindow)
        try await controller.waitUntilAuthorizationStarted()
        pumpCleanWindow(opsWindow)

        guard case .executing = opsVM.phase else {
            XCTFail("等待授权期间应处于 .executing 阶段")
            await controller.resumeHeldAuthorization(with: .success(auth))
            return
        }

        // 按精确文案定位「中止执行」按钮并触发
        guard let abortButton = findAXButtons(in: opsWindow, titled: "中止执行").first else {
            XCTFail("未能定位「中止执行」按钮")
            await controller.resumeHeldAuthorization(with: .success(auth))
            return
        }
        XCTAssertEqual(isAXEnabled(abortButton), true)
        pressAXControl(abortButton, in: opsWindow)
        let cancelRequested = await pumpUntil(window: opsWindow) {
            guard let currentAbort = self.findAXButtons(in: opsWindow, titled: "中止执行").first else {
                return false
            }
            return opsVM.isCancellingExecution && self.isAXEnabled(currentAbort) == false
        }
        XCTAssertTrue(cancelRequested, "点击中止执行后应立即进入取消请求态并禁用中止按钮")

        await controller.resumeHeldAuthorization(with: .success(auth))
        let cancelledReached = await pumpUntil(window: opsWindow) {
            opsVM.phase == .cancelled(manifest.id)
        }
        XCTAssertTrue(cancelledReached, "phase=\(opsVM.phase) err=\(String(describing: opsVM.errorMessage))")
        XCTAssertFalse(opsVM.isCancellingExecution)
        let execCount = await controller.executionCallCount()
        XCTAssertEqual(execCount, 0)
        let revoked = await controller.revokedAuthorizationIDs()
        XCTAssertEqual(revoked, [auth.id])
        XCTAssertTrue(opsVM.history.isEmpty)
    }

    @MainActor
    func testAXReadFailureIsNotTreatedAsDisabledOrUnchecked() {
        let probeWindow = mountRealCleanWindow(rootView: VStack {
            Button("AX探针按钮") {}
                .disabled(true)
        })
        guard let button = findAXButtons(in: probeWindow, titled: "AX探针按钮").first else {
            probeWindow.orderOut(nil)
            probeWindow.close()
            XCTFail("未能定位 AX 探针按钮")
            return
        }
        XCTAssertEqual(isAXEnabled(button), false)
        // 按钮没有勾选值属性，读取必须失败并返回 nil，绝不能默认为 false
        XCTAssertNil(isAXCheckboxChecked(button))
        if case .success = readAXCheckboxChecked(button) {
            XCTFail("无 AXValue 的按钮不应返回成功的勾选布尔值")
        }

        // 使用无内容离屏探针窗口与无效 AX 句柄，确保读取失败确定性返回 .failure 与 nil（不依赖 autorelease 释放时机）
        probeWindow.contentView = nil
        probeWindow.orderOut(nil)
        probeWindow.close()
        pumpCleanWindow(probeWindow)
        let invalidHandle = AXUIElementCreateApplication(0)
        XCTAssertNil(isAXEnabled(invalidHandle))
        XCTAssertNil(isAXCheckboxChecked(invalidHandle))
        guard case .failure = readAXEnabled(invalidHandle) else {
            XCTFail("无效 AX 句柄读取启用状态必须返回 .failure")
            return
        }
        guard case .failure = readAXCheckboxChecked(invalidHandle) else {
            XCTFail("无效 AX 句柄读取勾选状态必须返回 .failure")
            return
        }

        // 点击结果校验：读取失败或非预期错误都必须产出错误，绝不静默通过
        let readFail: Result<Bool, AXReadFailure> = .failure(.axError(.invalidUIElement, attribute: kAXEnabledAttribute))
        XCTAssertNotNil(Self.validateAXPressOutcome(preEnabled: readFail, status: .actionUnsupported, postEnabled: .success(false), expectEnabled: false))
        XCTAssertNotNil(Self.validateAXPressOutcome(preEnabled: .success(false), status: .success, postEnabled: readFail, expectEnabled: false))
        XCTAssertNotNil(Self.validateAXPressOutcome(preEnabled: .success(false), status: .illegalArgument, postEnabled: .success(false), expectEnabled: false))
        XCTAssertNil(Self.validateAXPressOutcome(preEnabled: .success(false), status: .actionUnsupported, postEnabled: .success(false), expectEnabled: false))
        XCTAssertNotNil(Self.validateAXPressOutcome(preEnabled: .success(false), status: .success, postEnabled: .success(false), expectEnabled: true))
        XCTAssertNotNil(Self.validateAXPressOutcome(preEnabled: .success(true), status: .cannotComplete, postEnabled: .success(true), expectEnabled: true))
        XCTAssertNil(Self.validateAXPressOutcome(preEnabled: .success(true), status: .success, postEnabled: .success(true), expectEnabled: true))
    }

    /// 跨版本 SQLite + ViewModel + 实窗渲染回归（macOS 15/26 均无跳过运行；不宣称按钮点击验证）。
    @MainActor
    func testSQLiteCrossConnectionPartialFailureAndNonOverwritingUndoWithWindowHosting() async throws {
        let env = try makeOpsEnvironment(capacitySequence: [10_000, 12_048])
        let fixture = try makeTieredThreeItemManifest(in: env)
        let manifest = fixture.manifest
        let r1Path = fixture.r1Path
        let r2Path = fixture.r2Path
        let r3Path = fixture.r3Path

        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })
        _ = NSApplication.shared
        let opsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        opsWindow.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: OpsCenterView(viewModel: opsVM))
        opsWindow.contentView = host
        pumpCleanWindow(opsWindow)
        defer {
            opsWindow.orderOut(nil)
            opsWindow.close()
        }
        XCTAssertGreaterThan(host.fittingSize.height, 0)

        let previewOK = await opsVM.beginPreview(for: manifest)
        XCTAssertTrue(previewOK)
        pumpCleanWindow(opsWindow)

        opsVM.confirmationDraft.isR1Confirmed = true
        opsVM.confirmationDraft.isR2ExplicitlyConfirmed = true
        opsVM.confirmationDraft.isR3ExtraConfirmed = true
        opsVM.confirmationDraft.r3ConfirmationReason = "   "
        XCTAssertFalse(opsVM.canConfirmAndExecute)

        opsVM.confirmationDraft.r3ConfirmationReason = "跨版本 SQLite 闭环回归"
        XCTAssertTrue(opsVM.canConfirmAndExecute)

        env.fs.mutateSize(path: r3Path, newSize: 8192)
        let rawSummary = await opsVM.confirmAndExecute()
        let summary = try XCTUnwrap(rawSummary)
        pumpCleanWindow(opsWindow)

        XCTAssertEqual(summary.status, .partiallyCompleted)
        XCTAssertNil(summary.estimatedReclaimableBytes)
        XCTAssertEqual(summary.observedVolumeDeltaBytes, 2048)
        XCTAssertFalse(env.fs.exists(at: r1Path))
        XCTAssertFalse(env.fs.exists(at: r2Path))
        XCTAssertTrue(env.fs.exists(at: r3Path))

        let r1Item = manifest.items[0]
        let r3Item = manifest.items[2]
        let persistedPartial = try await Self.loadPersistedOperation(id: manifest.id, from: env.databaseURL)
        XCTAssertEqual(persistedPartial?.status, .partiallyCompleted)
        XCTAssertEqual(persistedPartial?.outcomes.first(where: { $0.itemID == r3Item.id })?.status, .toctouMismatch)

        // 占坑冲突拒绝不覆盖撤销
        env.fs.putFile(path: r1Path, fileID: 8888, size: 64, modifiedAt: Self.baseDate)
        let conflictUndoOK = await opsVM.undoItem(operationID: summary.id, itemID: r1Item.id)
        pumpCleanWindow(opsWindow)
        XCTAssertFalse(conflictUndoOK)
        XCTAssertEqual(env.fs.entry(at: r1Path)?.identity.fileID, 8888)
        XCTAssertNotNil(opsVM.history.first?.undoErrorByItemID[r1Item.id])

        // 清场后还原原始 R1 并验证跨连接 SQLite 状态更新为 .restored
        _ = try env.fs.moveToTrash(verifiedPath: r1Path)
        let cleanUndoOK = await opsVM.undoItem(operationID: summary.id, itemID: r1Item.id)
        pumpCleanWindow(opsWindow)
        XCTAssertTrue(cleanUndoOK)
        XCTAssertEqual(env.fs.entry(at: r1Path)?.identity.fileID, 601)
        XCTAssertNil(opsVM.history.first?.undoErrorByItemID[r1Item.id])

        let persistedRestored = try await Self.loadPersistedOperation(id: manifest.id, from: env.databaseURL)
        XCTAssertEqual(persistedRestored?.outcomes.first(where: { $0.itemID == r1Item.id })?.status, .restored)

        try await env.close()
    }

    // MARK: - 9. OTASyncCoordinator 手动热更同步、策略切换与档案锁定可信恢复闭环

    @MainActor
    func testOTASyncCoordinatorAdapterManualUpdateRollbackAndAutoCheckToggle() async throws {
        let root = try XCTUnwrap(tempRootURL)
        let archiveURL = root.appendingPathComponent("ota-sync-archive.json")
        let signingKey = Curve25519.Signing.PrivateKey()

        let baselineJSON = try JSONSerialization.data(
            withJSONObject: ["schemaVersion": 1, "packVersion": "0.9.0", "rules": []],
            options: [.sortedKeys]
        )
        let baselinePack = try RulePackParser.parse(baselineJSON, source: .builtIn)
        let localPack = try RulePackParser.parse(baselineJSON, source: .local)

        let payloadV1 = try makeSignedOTAPayload(
            version: "1.0.0",
            signingKey: signingKey,
            now: Self.baseDate,
            rulePath: "~/Library/Caches/com.ota.sync.v1"
        )
        let untrustedKey = Curve25519.Signing.PrivateKey()
        let tamperedV2 = try makeSignedOTAPayload(
            version: "2.0.0",
            signingKey: untrustedKey,
            now: Self.baseDate.addingTimeInterval(60),
            rulePath: "~/Library/Caches/com.ota.sync.bad"
        )

        let fetcher = MockOTAFetcher(payload: payloadV1)
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: Self.testHome,
            publicKey: signingKey.publicKey,
            builtinPack: baselinePack,
            localPack: localPack,
            fetcher: fetcher,
            clock: { Self.baseDate.addingTimeInterval(120) }
        )
        let adapter = OTASyncCoordinatorAdapter(
            manager: manager,
            clock: { Self.baseDate.addingTimeInterval(120) }
        )
        let viewModel = CleanViewModel(otaController: adapter)

        // 默认关闭自动检查，支持手动检查
        await viewModel.refreshOTAStatus()
        XCTAssertTrue(viewModel.otaStatus.supportsManualSync)
        XCTAssertFalse(viewModel.otaStatus.isAutomaticCheckEnabled)
        XCTAssertTrue(viewModel.canCheckForOTAUpdates)
        XCTAssertNil(viewModel.otaStatus.activeVersion)

        // 手动检查更新成功激活 1.0.0
        await viewModel.checkForOTAUpdatesManually()
        XCTAssertNil(viewModel.lastErrorMessage)
        XCTAssertEqual(viewModel.otaStatus.activeVersion, "1.0.0")
        XCTAssertNotNil(viewModel.otaStatus.lastSuccessAt)
        XCTAssertEqual(viewModel.otaStatus.lastSyncOutcomeSummary, "已更新并免重启激活 OTA 1.0.0")

        // 切换为恶意签名包后再次手动检查：必须失败并保留既有 1.0.0 版本
        await fetcher.setPayload(tamperedV2)
        await viewModel.checkForOTAUpdatesManually()
        XCTAssertNotNil(viewModel.lastErrorMessage)
        XCTAssertNotNil(viewModel.otaStatus.lastSyncErrorMessage)
        XCTAssertEqual(viewModel.otaStatus.activeVersion, "1.0.0")

        // 切换自动检查策略持久化，并验证回滚基线
        await viewModel.setOTAAutomaticCheckEnabled(true)
        XCTAssertNil(viewModel.lastErrorMessage)
        XCTAssertTrue(viewModel.otaStatus.isAutomaticCheckEnabled)

        await viewModel.rollbackOTAToPrevious()
        XCTAssertNil(viewModel.lastErrorMessage)
        XCTAssertNil(viewModel.otaStatus.activeVersion)
    }

    @MainActor
    func testOTACorruptedArchiveLockedRecoveryRequiresTrustedWatermarkAndExplicitConfirmation() async throws {
        let root = try XCTUnwrap(tempRootURL)
        let archiveURL = root.appendingPathComponent("ota-corrupted-archive.json")
        try Data("{corrupted-ota-archive".utf8).write(to: archiveURL)

        let signingKey = Curve25519.Signing.PrivateKey()
        let baselineJSON = try JSONSerialization.data(
            withJSONObject: ["schemaVersion": 1, "packVersion": "0.9.0", "rules": []],
            options: [.sortedKeys]
        )
        let baselinePack = try RulePackParser.parse(baselineJSON, source: .builtIn)
        let localPack = try RulePackParser.parse(baselineJSON, source: .local)

        let validPayload = try makeSignedOTAPayload(
            version: "1.2.0",
            signingKey: signingKey,
            now: Self.baseDate.addingTimeInterval(300),
            rulePath: "~/Library/Caches/com.ota.recovered"
        )
        let fetcher = MockOTAFetcher(payload: validPayload)
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: Self.testHome,
            publicKey: signingKey.publicKey,
            builtinPack: baselinePack,
            localPack: localPack,
            fetcher: fetcher,
            clock: { Self.baseDate.addingTimeInterval(360) }
        )
        let adapter = OTASyncCoordinatorAdapter(
            manager: manager,
            clock: { Self.baseDate.addingTimeInterval(360) }
        )
        let viewModel = CleanViewModel(otaController: adapter)

        // 损坏档案启动即锁定，禁止手动更新与恢复（缺失可信水位线时 fail-closed）
        await viewModel.refreshOTAStatus()
        XCTAssertTrue(viewModel.otaStatus.isPausedForRecovery)
        XCTAssertNotNil(viewModel.otaStatus.lockReason)
        XCTAssertFalse(viewModel.canCheckForOTAUpdates)
        XCTAssertFalse(viewModel.canRecoverLockedOTAArchive)

        await viewModel.checkForOTAUpdatesManually()
        XCTAssertNotNil(viewModel.lastErrorMessage)
        XCTAssertTrue(viewModel.otaStatus.isPausedForRecovery)

        viewModel.requestLockedOTARecoveryConfirmation()
        XCTAssertFalse(viewModel.isConfirmingOTARecovery)
        XCTAssertNotNil(viewModel.lastErrorMessage)

        await viewModel.recoverLockedOTAArchiveToBaseline()
        XCTAssertNotNil(viewModel.lastErrorMessage)
        XCTAssertTrue(viewModel.otaStatus.isPausedForRecovery)

        // 目标侧核对已确认的锁定状态：锁定态下传入不匹配的锁定原因，权威目标必须拒绝恢复
        do {
            _ = try await adapter.recoverLockedArchiveToBaseline(
                trustedMinimumPublishedAt: Self.baseDate,
                expectedLockReason: "不匹配的锁定原因"
            )
            XCTFail("目标侧锁定原因不匹配时必须拒绝恢复")
        } catch {
            let snap = await manager.currentStatusSnapshot()
            XCTAssertTrue(snap.isArchiveLocked)
        }

        // 注入可信防倒退水位线 -> 两步确认 -> 恢复基线并解锁
        viewModel.trustedRecoveryWatermark = Self.baseDate
        XCTAssertTrue(viewModel.canRecoverLockedOTAArchive)
        viewModel.requestLockedOTARecoveryConfirmation()
        XCTAssertTrue(viewModel.isConfirmingOTARecovery)

        viewModel.cancelLockedOTARecoveryConfirmation()
        XCTAssertFalse(viewModel.isConfirmingOTARecovery)
        XCTAssertTrue(viewModel.otaStatus.isPausedForRecovery)

        viewModel.requestLockedOTARecoveryConfirmation()
        await viewModel.recoverLockedOTAArchiveToBaseline()
        XCTAssertNil(viewModel.lastErrorMessage)
        XCTAssertFalse(viewModel.isConfirmingOTARecovery)
        XCTAssertFalse(viewModel.otaStatus.isPausedForRecovery)
        XCTAssertNil(viewModel.otaStatus.activeVersion)

        // 解锁后可正常拉取高于保留水位线的新签名包
        await viewModel.checkForOTAUpdatesManually()
        XCTAssertNil(viewModel.lastErrorMessage)
        XCTAssertEqual(viewModel.otaStatus.activeVersion, "1.2.0")
    }

    @MainActor
    func testOTAManagerAdapterManualSyncFailsClosedAndViewModelRejectsConcurrentMutation() async throws {
        let root = try XCTUnwrap(tempRootURL)
        let archiveURL = root.appendingPathComponent("ota-manager-only.json")
        let signingKey = Curve25519.Signing.PrivateKey()
        let baselineJSON = try JSONSerialization.data(
            withJSONObject: ["schemaVersion": 1, "packVersion": "0.9.0", "rules": []],
            options: [.sortedKeys]
        )
        let baselinePack = try RulePackParser.parse(baselineJSON, source: .builtIn)
        let localPack = try RulePackParser.parse(baselineJSON, source: .local)
        let payload = try makeSignedOTAPayload(
            version: "1.0.0",
            signingKey: signingKey,
            now: Self.baseDate,
            rulePath: "~/Library/Caches/com.ota.only"
        )
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: Self.testHome,
            publicKey: signingKey.publicKey,
            builtinPack: baselinePack,
            localPack: localPack,
            fetcher: MockOTAFetcher(payload: payload),
            clock: { Self.baseDate.addingTimeInterval(60) }
        )

        let managerOnlyVM = CleanViewModel(otaController: OTAManagerAdapter(manager: manager))
        await managerOnlyVM.refreshOTAStatus()
        XCTAssertFalse(managerOnlyVM.otaStatus.supportsManualSync)
        XCTAssertFalse(managerOnlyVM.canCheckForOTAUpdates)
        await managerOnlyVM.checkForOTAUpdatesManually()
        XCTAssertNotNil(managerOnlyVM.lastErrorMessage)

        final class SuspendingOTAController: OTARulePackControlling, @unchecked Sendable {
            private let lock = NSLock()
            private var pendingContinuation: CheckedContinuation<Void, Error>?
            private var entered = false
            private var isCancelled = false
            private var enteredWaiters: [(id: UUID, gate: BoundedWaiterGate)] = []
            private var rawSyncCallCount = 0

            var syncCallCount: Int {
                lock.withLock { rawSyncCallCount }
            }

            func loadStatus() async -> CleanOTAStatusSnapshot {
                CleanOTAStatusSnapshot(supportsManualSync: true)
            }

            func rollbackToPrevious() async throws -> CleanOTAStatusSnapshot {
                CleanOTAStatusSnapshot(supportsManualSync: true)
            }

            func rollback(to version: String) async throws -> CleanOTAStatusSnapshot {
                CleanOTAStatusSnapshot(activeVersion: version, supportsManualSync: true)
            }

            func checkForUpdatesManually() async throws -> CleanOTAStatusSnapshot {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let outcome: (waiters: [BoundedWaiterGate], cancelled: Bool) = lock.withLock {
                        if isCancelled {
                            let waiters = enteredWaiters.map(\.gate)
                            enteredWaiters.removeAll()
                            return (waiters, true)
                        }
                        rawSyncCallCount += 1
                        pendingContinuation = continuation
                        entered = true
                        let waiters = enteredWaiters.map(\.gate)
                        enteredWaiters.removeAll()
                        return (waiters, false)
                    }
                    if outcome.cancelled {
                        outcome.waiters.forEach { $0.complete(with: .failure(CancellationError())) }
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    outcome.waiters.forEach { $0.complete(with: .success(())) }
                }
                return CleanOTAStatusSnapshot(activeVersion: "1.0.1", supportsManualSync: true)
            }

            func waitUntilEntered(timeoutSeconds: TimeInterval = 2.0) async throws {
                try await awaitWaiterWithTimeout(
                    description: "等待 OTA 控制器进入挂起",
                    timeoutSeconds: timeoutSeconds,
                    enqueue: { [self] waiterID, gate in
                        lock.withLock {
                            if isCancelled {
                                gate.complete(with: .failure(CancellationError()))
                                return false
                            }
                            if entered { return true }
                            enteredWaiters.append((id: waiterID, gate: gate))
                            return false
                        }
                    },
                    removeWaiter: { [self] waiterID in
                        lock.withLock {
                            guard let idx = enteredWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                            return enteredWaiters.remove(at: idx).gate
                        }
                    }
                )
            }

            func resume() {
                let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let current = pendingContinuation
                    pendingContinuation = nil
                    return current
                }
                continuation?.resume()
            }

            func cancelPending() {
                let pending = lock.withLock { () -> (CheckedContinuation<Void, Error>?, [BoundedWaiterGate]) in
                    isCancelled = true
                    let cont = pendingContinuation
                    pendingContinuation = nil
                    let waiters = enteredWaiters.map(\.gate)
                    enteredWaiters.removeAll()
                    return (cont, waiters)
                }
                pending.0?.resume(throwing: CancellationError())
                pending.1.forEach { $0.complete(with: .failure(CancellationError())) }
            }
        }

        let suspendingController = SuspendingOTAController()
        defer { suspendingController.cancelPending() }
        let concurrentVM = CleanViewModel(otaController: suspendingController)
        await concurrentVM.refreshOTAStatus()

        let firstTask = Task {
            await concurrentVM.checkForOTAUpdatesManually()
        }
        defer { firstTask.cancel() }
        try await suspendingController.waitUntilEntered()
        XCTAssertTrue(concurrentVM.isPerformingOTAOperation)

        // 进行中触发第二次变更必须被单飞互斥拒绝，不重入控制器
        await concurrentVM.checkForOTAUpdatesManually()
        XCTAssertEqual(suspendingController.syncCallCount, 1)
        XCTAssertEqual(concurrentVM.lastErrorMessage, "OTA 操作正在进行中，请等待当前操作完成")

        suspendingController.resume()
        await firstTask.value
        XCTAssertFalse(concurrentVM.isPerformingOTAOperation)
        XCTAssertEqual(concurrentVM.otaStatus.activeVersion, "1.0.1")
        XCTAssertNil(concurrentVM.lastErrorMessage)

        // 清理先于晚到请求进入：cancelPending 后晚到的 checkForUpdatesManually 绝不建立新挂起（通过有界门验证并超时显式释放）
        suspendingController.cancelPending()
        let lateOTALatch = ScopedWaiterLatch()
        let lateOTATask = Task { () -> Bool in
            defer { lateOTALatch.signal(key: "late-ota") }
            do {
                _ = try await suspendingController.checkForUpdatesManually()
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        do {
            try await lateOTALatch.wait(
                key: "late-ota",
                description: "等待已清理 OTA 替身晚到请求结束",
                timeoutSeconds: 1.0
            )
            let rejected = await lateOTATask.value
            XCTAssertTrue(rejected, "已清理的 OTA 替身不应挂起或成功返回")
        } catch {
            suspendingController.cancelPending()
            lateOTATask.cancel()
            _ = await lateOTATask.value
            throw error
        }
    }

    @MainActor
    func testOTARecoveryExecutionEnforcesBoundConfirmationAndOneShotConsumption() async throws {
        final class SpyRecoveryController: OTARulePackControlling, @unchecked Sendable {
            private let lock = NSLock()
            private var status: CleanOTAStatusSnapshot
            private(set) var recoveryWatermarks: [Date?] = []
            private(set) var expectedLockReasons: [String?] = []

            init(initialStatus: CleanOTAStatusSnapshot) {
                self.status = initialStatus
            }

            func setStatus(_ newStatus: CleanOTAStatusSnapshot) {
                lock.withLock { status = newStatus }
            }

            func loadStatus() async -> CleanOTAStatusSnapshot {
                lock.withLock { status }
            }

            func rollbackToPrevious() async throws -> CleanOTAStatusSnapshot {
                lock.withLock { status }
            }

            func rollback(to version: String) async throws -> CleanOTAStatusSnapshot {
                lock.withLock { status }
            }

            func recoverLockedArchiveToBaseline(
                trustedMinimumPublishedAt: Date?,
                expectedLockReason: String?
            ) async throws -> CleanOTAStatusSnapshot {
                lock.withLock {
                    recoveryWatermarks.append(trustedMinimumPublishedAt)
                    expectedLockReasons.append(expectedLockReason)
                    status = CleanOTAStatusSnapshot(
                        activeVersion: nil,
                        rollbackVersions: [],
                        isPausedForRecovery: false,
                        lockReason: nil,
                        supportsManualSync: true,
                        lastSyncOutcomeSummary: "已备份损坏档案并恢复至内置基线"
                    )
                    return status
                }
            }
        }

        let lockedStatusA = CleanOTAStatusSnapshot(
            isPausedForRecovery: true,
            lockReason: "档案哈希不一致",
            supportsManualSync: true
        )
        let spy = SpyRecoveryController(initialStatus: lockedStatusA)
        let watermark1 = Self.baseDate
        let watermark2 = Self.baseDate.addingTimeInterval(120)
        let vm = CleanViewModel(otaController: spy, trustedRecoveryWatermark: watermark1)
        await vm.refreshOTAStatus()

        // 1. 未经二次确认直接调用恢复入口 -> 拒绝且控制器收到 0 次调用
        await vm.recoverLockedOTAArchiveToBaseline()
        XCTAssertEqual(spy.recoveryWatermarks.count, 0)
        XCTAssertNotNil(vm.lastErrorMessage)

        // 2. 确认后又取消 -> 拒绝且控制器收到 0 次调用
        vm.requestLockedOTARecoveryConfirmation()
        XCTAssertTrue(vm.isConfirmingOTARecovery)
        vm.cancelLockedOTARecoveryConfirmation()
        XCTAssertFalse(vm.isConfirmingOTARecovery)
        await vm.recoverLockedOTAArchiveToBaseline()
        XCTAssertEqual(spy.recoveryWatermarks.count, 0)
        XCTAssertNotNil(vm.lastErrorMessage)

        // 3. 确认后宿主水位线发生变更 -> 自动失效并拒绝，控制器仍为 0 次调用
        vm.requestLockedOTARecoveryConfirmation()
        XCTAssertTrue(vm.isConfirmingOTARecovery)
        vm.trustedRecoveryWatermark = watermark2
        XCTAssertFalse(vm.isConfirmingOTARecovery)
        await vm.recoverLockedOTAArchiveToBaseline()
        XCTAssertEqual(spy.recoveryWatermarks.count, 0)
        XCTAssertNotNil(vm.lastErrorMessage)

        // 4. 确认后锁定状态在后台刷新中发生变化 -> 自动失效并拒绝，控制器仍为 0 次调用
        vm.requestLockedOTARecoveryConfirmation()
        XCTAssertTrue(vm.isConfirmingOTARecovery)
        spy.setStatus(CleanOTAStatusSnapshot(
            isPausedForRecovery: true,
            lockReason: "锁定原因已更新",
            supportsManualSync: true
        ))
        await vm.refreshOTAStatus()
        XCTAssertFalse(vm.isConfirmingOTARecovery)
        await vm.recoverLockedOTAArchiveToBaseline()
        XCTAssertEqual(spy.recoveryWatermarks.count, 0)

        // 5. 正常确认并执行一次 -> 控制器精确收到 1 次且绑定 watermark2；再次直接调用被一次性消费拦截
        vm.requestLockedOTARecoveryConfirmation()
        XCTAssertTrue(vm.isConfirmingOTARecovery)
        await vm.recoverLockedOTAArchiveToBaseline()
        XCTAssertEqual(spy.recoveryWatermarks, [watermark2])
        XCTAssertEqual(spy.expectedLockReasons, ["锁定原因已更新"])
        XCTAssertFalse(vm.isConfirmingOTARecovery)
        XCTAssertFalse(vm.otaStatus.isPausedForRecovery)
        XCTAssertNil(vm.lastErrorMessage)

        await vm.recoverLockedOTAArchiveToBaseline()
        XCTAssertEqual(spy.recoveryWatermarks.count, 1)
        XCTAssertNotNil(vm.lastErrorMessage)
    }

    // MARK: - 10. 事务中心跨重启持久化历史加载与对账故障 fail-closed 撤销锁

    @MainActor
    func testOpsCenterLoadsPersistedHistoryAcrossRelaunchAndPreservesUnknownVolumeDelta() async throws {
        let env1 = try makeOpsEnvironment(capacitySequence: [10_000, 14_096])
        let targetPath = "\(Self.testHome)/Library/Caches/com.example.relaunch/a.cache"
        env1.fs.putFile(path: targetPath, fileID: 901, size: 4096, modifiedAt: Self.baseDate)

        let item = DeletionCandidate(
            identity: FileIdentity(volumeID: 10, fileID: 901),
            canonicalPath: targetPath,
            resolvedPath: targetPath,
            fileType: .regularFile,
            logicalBytes: 4096,
            estimatedReclaimableBytes: 4096,
            modifiedAt: Self.baseDate,
            riskLevel: .r1,
            ruleID: "cache.relaunch",
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(
            from: [item],
            operationType: .cleanup,
            denylist: env1.denylist,
            createdAt: Self.baseDate
        )

        let opsVM1 = OpsCenterViewModel(service: env1.service, clock: { Self.baseDate })
        let previewOK = await opsVM1.beginPreview(for: manifest)
        XCTAssertTrue(previewOK)
        opsVM1.confirmationDraft.isR1Confirmed = true
        let summary1 = await opsVM1.confirmAndExecute()
        XCTAssertNil(opsVM1.errorMessage)
        XCTAssertEqual(summary1?.status, .completed)
        XCTAssertEqual(summary1?.observedVolumeDeltaBytes, 4096)
        try await env1.close()

        // 模拟应用重启：用同一临时 dbURL 与同一内存文件系统重建全新的 Executor / Service / ViewModel
        let authority2 = AuthorizationAuthority()
        let probe2 = InMemoryProbe(fs: env1.fs)
        let clock2: @Sendable () -> Date = { Self.baseDate.addingTimeInterval(60) }
        let executor2 = try DeletionExecutorActor(
            databaseURL: env1.databaseURL,
            authority: authority2,
            preflightVerifier: PreflightVerifier(clock: clock2),
            probe: probe2,
            trashAdapter: InMemoryTrashAdapter(fs: env1.fs),
            capacityMeasurer: SequenceCapacityMeasurer(values: []),
            denylist: env1.denylist,
            clock: clock2
        )
        let undoExecutor2 = try UndoExecutorActor(
            databaseURL: env1.databaseURL,
            restoreAdapter: InMemoryUndoRestoreAdapter(fs: env1.fs),
            probe: probe2,
            destinationChecker: InMemoryUndoDestinationChecker(fs: env1.fs),
            denylist: env1.denylist,
            clock: clock2
        )
        let service2 = DeletionTransactionService(
            authority: authority2,
            preflightVerifier: PreflightVerifier(clock: clock2),
            executor: executor2,
            undoExecutor: undoExecutor2,
            denylist: env1.denylist,
            clock: clock2
        )
        let opsVM2 = OpsCenterViewModel(service: service2, clock: clock2)
        await opsVM2.loadPersistedHistory()

        XCTAssertFalse(opsVM2.isHistoryBlockedByError)
        XCTAssertNil(opsVM2.historyLoadError)
        XCTAssertEqual(opsVM2.history.count, 1)
        let loaded = try XCTUnwrap(opsVM2.history.first)
        XCTAssertEqual(loaded.id, manifest.id)
        XCTAssertEqual(loaded.status, .completed)
        // 跨重启未知整卷容量变化必须保持 nil，绝不显示为 0
        XCTAssertNil(loaded.observedVolumeDeltaBytes)
        XCTAssertTrue(loaded.canUndo(itemID: manifest.items[0].id))

        // 跨重启后仍可执行不覆盖安全撤销
        let undoOK = await opsVM2.undoItem(operationID: loaded.id, itemID: manifest.items[0].id)
        XCTAssertTrue(undoOK)
        XCTAssertEqual(env1.fs.entry(at: targetPath)?.identity.fileID, 901)
        XCTAssertEqual(opsVM2.history.first?.outcomes.first?.status, .restored)

        try await executor2.close()
        try await undoExecutor2.close()
    }

    @MainActor
    func testOpsCenterLocksUndoFailClosedWhenReconciliationJournalCorruptedOrPending() async throws {
        let env = try makeOpsEnvironment(capacitySequence: [10_000, 12_048])
        let targetPath = "\(Self.testHome)/Library/Caches/com.example.reconcile/b.cache"
        env.fs.putFile(path: targetPath, fileID: 902, size: 2048, modifiedAt: Self.baseDate)

        let item = DeletionCandidate(
            identity: FileIdentity(volumeID: 10, fileID: 902),
            canonicalPath: targetPath,
            resolvedPath: targetPath,
            fileType: .regularFile,
            logicalBytes: 2048,
            estimatedReclaimableBytes: 2048,
            modifiedAt: Self.baseDate,
            riskLevel: .r1,
            ruleID: "cache.reconcile",
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(
            from: [item],
            operationType: .cleanup,
            denylist: env.denylist,
            createdAt: Self.baseDate
        )

        let opsVM = OpsCenterViewModel(service: env.service, clock: { Self.baseDate })
        _ = await opsVM.beginPreview(for: manifest)
        opsVM.confirmationDraft.isR1Confirmed = true
        let summary = await opsVM.confirmAndExecute()
        XCTAssertNil(opsVM.errorMessage)
        XCTAssertEqual(summary?.status, .completed)

        // 1. 对账日志损坏 -> loadPersistedHistory 报错且锁定全部撤销（零调用 restore）
        let journalURL = ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL)
        try Data("{corrupted-reconciliation".utf8).write(to: journalURL)
        await opsVM.loadPersistedHistory()

        XCTAssertTrue(opsVM.isHistoryBlockedByError)
        XCTAssertNotNil(opsVM.historyLoadError)
        let blockedUndo = await opsVM.undoItem(operationID: manifest.id, itemID: manifest.items[0].id)
        XCTAssertFalse(blockedUndo)
        XCTAssertEqual(env.fs.restoreCallCount, 0)

        // 清理损坏日志并写入一条真实未决记录 -> loadPersistedHistory 解锁读取、清除历史故障旧全局提示并暴露未决对账，拒绝该操作撤销
        try? FileManager.default.removeItem(at: journalURL)
        let journal = ReconciliationJournal(journalURL: journalURL)
        try journal.markPendingReconciliation(
            operationID: manifest.id,
            itemID: manifest.items[0].id,
            originalPath: targetPath,
            state: .unresolvedDestination,
            trashPath: summary?.outcomes.first?.trashPath,
            errorReason: "模拟崩溃遗留未决对账",
            at: Self.baseDate
        )
        await opsVM.loadPersistedHistory()

        XCTAssertFalse(opsVM.isHistoryBlockedByError)
        XCTAssertNil(opsVM.historyLoadError)
        XCTAssertNil(opsVM.errorMessage)
        let refreshed = try XCTUnwrap(opsVM.history.first)
        XCTAssertEqual(refreshed.pendingReconciliationRecords.count, 1)
        XCTAssertFalse(refreshed.canUndo(itemID: manifest.items[0].id))

        let pendingUndo = await opsVM.undoItem(operationID: manifest.id, itemID: manifest.items[0].id)
        XCTAssertFalse(pendingUndo)
        XCTAssertEqual(env.fs.restoreCallCount, 0)

        // 2b. 历史核验失败后触发其他操作错误，随后恢复对账日志并刷新 -> 绝不覆盖该其他操作错误
        try Data("{corrupted-again".utf8).write(to: journalURL)
        await opsVM.loadPersistedHistory()
        XCTAssertTrue(opsVM.isHistoryBlockedByError)
        XCTAssertNotNil(opsVM.errorMessage)

        let previewForOpError = await opsVM.beginPreview(for: manifest)
        XCTAssertTrue(previewForOpError)
        let blockedWithoutConfirm = await opsVM.confirmAndExecute()
        XCTAssertNil(blockedWithoutConfirm)
        let operationErrorBeforeRecovery = opsVM.errorMessage
        XCTAssertEqual(operationErrorBeforeRecovery, "请先完成当前清单所需的全部分层风险确认")

        try? FileManager.default.removeItem(at: journalURL)
        await opsVM.loadPersistedHistory()
        XCTAssertFalse(opsVM.isHistoryBlockedByError)
        XCTAssertNil(opsVM.historyLoadError)
        XCTAssertEqual(opsVM.errorMessage, operationErrorBeforeRecovery)

        try await env.close()

        // 3. 空库（0 条操作）但对账日志损坏 -> 必须核验失败并锁定撤销，绝不当成健康空历史
        let emptyEnv = try makeOpsEnvironment()
        let emptyJournalURL = ReconciliationJournal.defaultURL(forDatabaseURL: emptyEnv.databaseURL)
        try Data("{empty-db-corrupted-journal".utf8).write(to: emptyJournalURL)
        let emptyOpsVM = OpsCenterViewModel(service: emptyEnv.service, clock: { Self.baseDate })
        XCTAssertEqual(emptyOpsVM.historyVerificationState, .unverified)
        XCTAssertFalse(emptyOpsVM.historyEmptyStateDescription.contains("暂无已执行事务记录"))
        XCTAssertTrue(emptyOpsVM.historyEmptyStateDescription.contains("尚未读取"))
        let unverifiedUndo = await emptyOpsVM.undoItem(operationID: UUID(), itemID: UUID())
        XCTAssertFalse(unverifiedUndo)
        XCTAssertEqual(emptyEnv.fs.restoreCallCount, 0)

        await emptyOpsVM.loadPersistedHistory()
        XCTAssertTrue(emptyOpsVM.isHistoryBlockedByError)
        XCTAssertNotNil(emptyOpsVM.historyLoadError)
        XCTAssertNotNil(emptyOpsVM.errorMessage)
        XCTAssertTrue(emptyOpsVM.historyEmptyStateDescription.contains("核验失败"))
        let emptyCorruptUndo = await emptyOpsVM.undoItem(operationID: UUID(), itemID: UUID())
        XCTAssertFalse(emptyCorruptUndo)
        XCTAssertEqual(emptyEnv.fs.restoreCallCount, 0)

        // 清理空库损坏日志并重新加载 -> 进入 .verified 空历史，清除旧历史故障提示，对不存在事务发起撤销仍零调用 restore
        try? FileManager.default.removeItem(at: emptyJournalURL)
        await emptyOpsVM.loadPersistedHistory()
        XCTAssertEqual(emptyOpsVM.historyVerificationState, .verified)
        XCTAssertTrue(emptyOpsVM.history.isEmpty)
        XCTAssertNil(emptyOpsVM.errorMessage)
        XCTAssertEqual(emptyOpsVM.historyEmptyStateDescription, "已核验：暂无已执行事务记录")
        let unknownTargetUndo = await emptyOpsVM.undoItem(operationID: UUID(), itemID: UUID())
        XCTAssertFalse(unknownTargetUndo)
        XCTAssertEqual(emptyEnv.fs.restoreCallCount, 0)

        try await emptyEnv.close()
    }

    private final class SuspendingHistoryService: CleanTransactionServicing, @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<[OperationExecutionSummary], Error>] = []
        private var loadWaiters: [(id: UUID, targetCount: Int, gate: BoundedWaiterGate)] = []
        private var startedLoadCount = 0
        private(set) var restoreCallCount = 0
        private let inner: DeletionTransactionService

        init(inner: DeletionTransactionService) {
            self.inner = inner
        }

        func staticPreflight(manifest: OperationManifest) async throws -> StaticPreflightReport {
            try await inner.staticPreflight(manifest: manifest)
        }

        func issueAuthorization(manifest: OperationManifest, confirmation: RiskConfirmation) async throws -> DeletionAuthorization {
            try await inner.issueAuthorization(manifest: manifest, confirmation: confirmation)
        }

        func revokeAuthorization(authorizationID: UUID, reason: String) async {
            await inner.revokeAuthorization(authorizationID: authorizationID, reason: reason)
        }

        func execute(
            manifest: OperationManifest,
            authorization: DeletionAuthorization,
            cancellationCheck: (@Sendable () -> Bool)?
        ) async throws -> DeletionExecutionResult {
            try await inner.execute(
                manifest: manifest,
                authorization: authorization,
                cancellationCheck: cancellationCheck
            )
        }

        func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
            lock.withLock { restoreCallCount += 1 }
            return try await inner.restore(operationID: operationID, itemID: itemID)
        }

        func loadRecentHistory(limit: Int) async throws -> [OperationExecutionSummary] {
            _ = limit
            return try await withCheckedThrowingContinuation { cont in
                let satisfiedWaiters = lock.withLock { () -> [BoundedWaiterGate] in
                    startedLoadCount += 1
                    continuations.append(cont)
                    var ready: [BoundedWaiterGate] = []
                    loadWaiters.removeAll { waiter in
                        if startedLoadCount >= waiter.targetCount {
                            ready.append(waiter.gate)
                            return true
                        }
                        return false
                    }
                    return ready
                }
                for waiter in satisfiedWaiters {
                    waiter.complete(with: .success(()))
                }
            }
        }

        func waitUntilHistoryLoadCount(atLeast targetCount: Int, timeoutSeconds: TimeInterval = 2.0) async throws {
            try await awaitWaiterWithTimeout(
                description: "等待历史加载进入次数 >= \(targetCount)",
                timeoutSeconds: timeoutSeconds,
                enqueue: { [self] waiterID, gate in
                    lock.withLock {
                        if startedLoadCount >= targetCount {
                            return true
                        }
                        loadWaiters.append((id: waiterID, targetCount: targetCount, gate: gate))
                        return false
                    }
                },
                removeWaiter: { [self] waiterID in
                    lock.withLock {
                        guard let idx = loadWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                        return loadWaiters.remove(at: idx).gate
                    }
                }
            )
        }

        func resumeHistoryLoad(with summaries: [OperationExecutionSummary]) {
            let cont = lock.withLock { () -> CheckedContinuation<[OperationExecutionSummary], Error>? in
                guard !continuations.isEmpty else { return nil }
                return continuations.removeFirst()
            }
            cont?.resume(returning: summaries)
        }

        func failHistoryLoad(with error: Error) {
            let cont = lock.withLock { () -> CheckedContinuation<[OperationExecutionSummary], Error>? in
                guard !continuations.isEmpty else { return nil }
                return continuations.removeFirst()
            }
            cont?.resume(throwing: error)
        }
    }

    @MainActor
    func testStaleHistoryLoadCannotOverwriteNewerExecutionOrClearNewerState() async throws {

        let env = try makeOpsEnvironment(capacitySequence: [10_000, 11_024])
        let stalePath = "\(Self.testHome)/Library/Caches/com.example.stale/c.cache"
        env.fs.putFile(path: stalePath, fileID: 903, size: 1024, modifiedAt: Self.baseDate)

        let service = SuspendingHistoryService(inner: env.service)
        let opsVM = OpsCenterViewModel(service: service, clock: { Self.baseDate })
        let candidate = DeletionCandidate(
            identity: FileIdentity(volumeID: 10, fileID: 903),
            canonicalPath: stalePath,
            resolvedPath: stalePath,
            fileType: .regularFile,
            logicalBytes: 1024,
            estimatedReclaimableBytes: 1024,
            modifiedAt: Self.baseDate,
            riskLevel: .r1,
            ruleID: "cache.stale",
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(
            from: [candidate],
            operationType: .cleanup,
            denylist: env.denylist,
            createdAt: Self.baseDate
        )

        let historyTask = Task {
            await opsVM.loadPersistedHistory()
        }
        try await service.waitUntilHistoryLoadCount(atLeast: 1)
        XCTAssertTrue(opsVM.isLoadingHistory)

        _ = await opsVM.beginPreview(for: manifest)
        opsVM.confirmationDraft.isR1Confirmed = true
        let executed = await opsVM.confirmAndExecute()
        XCTAssertEqual(executed?.id, manifest.id)
        XCTAssertEqual(opsVM.history.count, 1)
        // 被替代的加载必须立即复位 isLoadingHistory，不让刷新永久禁用
        XCTAssertFalse(opsVM.isLoadingHistory)

        // 发起第二次新加载后让第一次过期加载先返回 -> 既不覆写历史也不清掉第二次的 isLoadingHistory
        let secondHistoryTask = Task {
            await opsVM.loadPersistedHistory()
        }
        try await service.waitUntilHistoryLoadCount(atLeast: 2)
        XCTAssertTrue(opsVM.isLoadingHistory)

        // 第一次过期加载返回空列表，绝不能覆盖已执行的事务历史或清掉第二次加载的忙状态
        service.resumeHistoryLoad(with: [])
        await historyTask.value

        XCTAssertEqual(opsVM.history.count, 1)
        XCTAssertEqual(opsVM.history.first?.id, manifest.id)
        XCTAssertTrue(opsVM.isLoadingHistory)

        // 第二次加载返回 -> 正常完成并复位 isLoadingHistory
        service.resumeHistoryLoad(with: [try XCTUnwrap(executed)])
        await secondHistoryTask.value
        XCTAssertFalse(opsVM.isLoadingHistory)
        XCTAssertEqual(opsVM.historyVerificationState, .verified)

        try await env.close()
    }

    @MainActor
    func testUndoBlockedDuringInFlightHistoryReverificationAndRestoredAfterCompletion() async throws {
        let env = try makeOpsEnvironment(capacitySequence: [10_000, 11_024])
        let targetPath = "\(Self.testHome)/Library/Caches/com.example.reverify/d.cache"
        env.fs.putFile(path: targetPath, fileID: 904, size: 1024, modifiedAt: Self.baseDate)

        let service = SuspendingHistoryService(inner: env.service)
        let opsVM = OpsCenterViewModel(service: service, clock: { Self.baseDate })
        let candidate = DeletionCandidate(
            identity: FileIdentity(volumeID: 10, fileID: 904),
            canonicalPath: targetPath,
            resolvedPath: targetPath,
            fileType: .regularFile,
            logicalBytes: 1024,
            estimatedReclaimableBytes: 1024,
            modifiedAt: Self.baseDate,
            riskLevel: .r1,
            ruleID: "cache.reverify",
            isSelected: true
        )
        let manifest = try ManifestBuilder.build(
            from: [candidate],
            operationType: .cleanup,
            denylist: env.denylist,
            createdAt: Self.baseDate
        )
        let itemID = manifest.items[0].id

        // 1. 首次加载挂起期间：提示明确为「正在核验」，绝不显示「暂无已执行事务记录」
        let initialLoadTask = Task { await opsVM.loadPersistedHistory() }
        try await service.waitUntilHistoryLoadCount(atLeast: 1)
        XCTAssertTrue(opsVM.isLoadingHistory)
        XCTAssertTrue(opsVM.historyEmptyStateDescription.contains("正在核验"))
        service.resumeHistoryLoad(with: [])
        await initialLoadTask.value
        XCTAssertEqual(opsVM.historyVerificationState, .verified)
        XCTAssertEqual(opsVM.historyEmptyStateDescription, "已核验：暂无已执行事务记录")

        // 2. 执行一笔清理事务后进入可撤销状态
        _ = await opsVM.beginPreview(for: manifest)
        opsVM.confirmationDraft.isR1Confirmed = true
        let rawExecuted = await opsVM.confirmAndExecute()
        let executed = try XCTUnwrap(rawExecuted)
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed.id, itemID: itemID))

        // 3. 重新核验挂起期间：按钮许可条件与入口同步拦截撤销，且零调用 restore
        let reverifyTask = Task { await opsVM.loadPersistedHistory() }
        try await service.waitUntilHistoryLoadCount(atLeast: 2)
        XCTAssertTrue(opsVM.isLoadingHistory)
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed.id, itemID: itemID))

        let blockedDuringReverify = await opsVM.undoItem(operationID: executed.id, itemID: itemID)
        XCTAssertFalse(blockedDuringReverify)
        XCTAssertEqual(service.restoreCallCount, 0)
        XCTAssertEqual(env.fs.restoreCallCount, 0)

        // 4. 核验完成后恢复撤销能力并成功还原
        service.resumeHistoryLoad(with: [executed])
        await reverifyTask.value
        XCTAssertFalse(opsVM.isLoadingHistory)
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed.id, itemID: itemID))

        let undoOK = await opsVM.undoItem(operationID: executed.id, itemID: itemID)
        XCTAssertTrue(undoOK)
        XCTAssertEqual(service.restoreCallCount, 1)
        XCTAssertEqual(env.fs.restoreCallCount, 1)
        XCTAssertEqual(opsVM.history.first?.outcomes.first?.status, .restored)
        XCTAssertNil(opsVM.errorMessage)

        // 5. 对另一笔可撤销事务验证挂起刷新最终失败路径：刷新前可撤销 -> 刷新中零调用 -> 失败后保持锁定且零调用
        let targetPath2 = "\(Self.testHome)/Library/Caches/com.example.reverify/e.cache"
        env.fs.putFile(path: targetPath2, fileID: 905, size: 1024, modifiedAt: Self.baseDate)
        let candidate2 = DeletionCandidate(
            identity: FileIdentity(volumeID: 10, fileID: 905),
            canonicalPath: targetPath2,
            resolvedPath: targetPath2,
            fileType: .regularFile,
            logicalBytes: 1024,
            estimatedReclaimableBytes: 1024,
            modifiedAt: Self.baseDate,
            riskLevel: .r1,
            ruleID: "cache.reverify.fail",
            isSelected: true
        )
        let manifest2 = try ManifestBuilder.build(
            from: [candidate2],
            operationType: .cleanup,
            denylist: env.denylist,
            createdAt: Self.baseDate
        )
        let itemID2 = manifest2.items[0].id
        _ = await opsVM.beginPreview(for: manifest2)
        opsVM.confirmationDraft.isR1Confirmed = true
        let rawExecuted2 = await opsVM.confirmAndExecute()
        let executed2 = try XCTUnwrap(rawExecuted2)
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed2.id, itemID: itemID2))

        let failingReverifyTask = Task { await opsVM.loadPersistedHistory() }
        try await service.waitUntilHistoryLoadCount(atLeast: 3)
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed2.id, itemID: itemID2))
        let blockedBeforeFail = await opsVM.undoItem(operationID: executed2.id, itemID: itemID2)
        XCTAssertFalse(blockedBeforeFail)
        XCTAssertEqual(service.restoreCallCount, 1)

        service.failHistoryLoad(with: SpaceGuardError.storageError(reason: "模拟对账日志校验失败"))
        await failingReverifyTask.value
        XCTAssertTrue(opsVM.isHistoryBlockedByError)
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed2.id, itemID: itemID2))
        let blockedAfterFail = await opsVM.undoItem(operationID: executed2.id, itemID: itemID2)
        XCTAssertFalse(blockedAfterFail)
        XCTAssertEqual(service.restoreCallCount, 1)

        try await env.close()
    }

    // MARK: - 11. #176 主窗口 .operations 纯只读宿主与可注入离线快照

    @MainActor
    func testOpsReadOnlyHostViewModelStateTransitionsStaleLoadIsolationAndLocalLedger() async throws {
        // 1. 默认未配置数据源 -> .unselected，不触碰任何磁盘 SQLite
        let hostVM = OpsReadOnlyHostViewModel()
        XCTAssertEqual(hostVM.state, .unselected)
        XCTAssertNil(hostVM.activeSourceLabel)
        await hostVM.reload()
        XCTAssertEqual(hostVM.state, .unselected)

        // 2. 加载真实只读快照 -> 暴露未决对账与未知实测卷变化，且可清除恢复 .unselected
        let fixedDate = Date(timeIntervalSince1970: 1_750_000_000)
        let opID = UUID()
        let itemID = UUID()
        let item = OperationManifestItem(
            id: itemID,
            identity: FileIdentity(volumeID: 1, fileID: 1001),
            canonicalPath: "/tmp/spaceguard-ops-check/cache.bin",
            fileType: .regularFile,
            logicalBytes: 4096,
            modifiedAt: fixedDate,
            riskLevel: .r1,
            ruleID: "builtin.macos.user.caches"
        )
        let manifest = OperationManifest(
            id: opID,
            createdAt: fixedDate,
            operationType: .cleanup,
            items: [item],
            estimatedReclaimableBytes: 4096
        )
        let outcome = OperationItemOutcome(itemID: itemID, status: .completed, trashPath: "/tmp/Trash/cache.bin", error: nil)
        let pending = ReconciliationRecord(
            operationID: opID,
            itemID: itemID,
            originalPath: item.canonicalPath,
            trashPath: outcome.trashPath,
            state: .unresolvedDestination,
            errorReason: "未决对账记录",
            updatedAt: fixedDate
        )
        let injectedEntry = OpsReadOnlyHistoryEntry(
            manifest: manifest,
            status: .partiallyCompleted,
            outcomes: [outcome],
            actualFreedBytes: nil,
            observedVolumeDeltaBytes: nil,
            pendingReconciliationRecords: [pending]
        )
        let snapshotProvider = InjectedOpsReadOnlyHistoryProvider(
            sourceLabel: "测试注入只读事务快照",
            summaries: [injectedEntry]
        )
        await hostVM.load(provider: snapshotProvider)
        guard case let .verified(verifiedSummaries) = hostVM.state else {
            XCTFail("期望状态为 .verified，实际为 \(hostVM.state)")
            return
        }
        XCTAssertEqual(verifiedSummaries.count, 1)
        XCTAssertEqual(verifiedSummaries.first?.pendingReconciliationRecords.count, 1)
        XCTAssertNil(verifiedSummaries.first?.observedVolumeDeltaBytes)
        XCTAssertEqual(hostVM.activeSourceLabel, snapshotProvider.sourceLabel)

        hostVM.clearProvider()
        XCTAssertEqual(hostVM.state, .unselected)
        XCTAssertNil(hostVM.activeSourceLabel)

        // 3. 挂起加载期间被 clearProvider() 取消 -> 过期完成绝不能覆盖 .unselected
        final class SuspendingReadOnlyProvider: OpsReadOnlyHistoryProviding, @unchecked Sendable {
            let sourceLabel = "挂起测试只读源"
            private let lock = NSLock()
            private var continuation: CheckedContinuation<[OpsReadOnlyHistoryEntry], Error>?
            private var waiter: CheckedContinuation<Void, Never>?
            private var started = false

            func loadReadOnlyHistory() async throws -> [OpsReadOnlyHistoryEntry] {
                try await withCheckedThrowingContinuation { cont in
                    let pendingWaiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                        started = true
                        continuation = cont
                        let w = waiter
                        waiter = nil
                        return w
                    }
                    pendingWaiter?.resume()
                }
            }

            func waitUntilStarted() async {
                await withCheckedContinuation { cont in
                    let already = lock.withLock { () -> Bool in
                        if started { return true }
                        waiter = cont
                        return false
                    }
                    if already { cont.resume() }
                }
            }

            func resume(with summaries: [OpsReadOnlyHistoryEntry]) {
                let cont = lock.withLock { () -> CheckedContinuation<[OpsReadOnlyHistoryEntry], Error>? in
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(returning: summaries)
            }
        }

        let suspendingProvider = SuspendingReadOnlyProvider()
        let staleTask = Task { await hostVM.load(provider: suspendingProvider) }
        await suspendingProvider.waitUntilStarted()
        XCTAssertEqual(hostVM.state, .loading)

        hostVM.clearProvider()
        XCTAssertEqual(hostVM.state, .unselected)
        suspendingProvider.resume(with: verifiedSummaries)
        await staleTask.value
        XCTAssertEqual(hostVM.state, .unselected)

        // 4. 失败数据源 -> .failed 状态，明确提示错误而不伪装为空历史
        let failingProvider = InjectedOpsReadOnlyHistoryProvider(sourceLabel: "损坏快照") {
            throw SpaceGuardError.storageError(reason: "模拟对账或快照损坏")
        }
        await hostVM.load(provider: failingProvider)
        if case let .failed(reason) = hostVM.state {
            XCTAssertTrue(reason.contains("模拟对账或快照损坏"))
        } else {
            XCTFail("期望状态为 .failed，实际为 \(hostVM.state)")
        }
    }

    @MainActor
    func testMainWindowOperationsAndHostPageMountCleanlyInNSHostingView() {
        let shellState = AppShellState()
        shellState.navigate(to: .operations)
        let mainHost = NSHostingView(rootView: MainWindowView(shellState: shellState))
        mainHost.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        mainHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(mainHost.fittingSize.height, 0)

        let page = OpsReadOnlyHostPage(
            fdaChecker: shellState.fdaChecker,
            localization: shellState.localization,
            provider: LocalOperationsLedgerProvider(
                databaseURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("nonexistent-\(UUID().uuidString).sqlite3")
            )
        )
        let pageHost = NSHostingView(rootView: page)
        pageHost.frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        pageHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(pageHost.fittingSize.height, 0)
    }

    // MARK: - 12. OpsCenterViewModel 撤销单飞互斥与 storageError 重新核验

    private final class SuspendingRestoreService: CleanTransactionServicing, @unchecked Sendable {
        private let lock = NSLock()
        private let inner: DeletionTransactionService
        private var suspendNextRestore = true
        private var restoreContinuation: CheckedContinuation<Void, Never>?
        private var restoreEntered = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var queuedHistoryResult: Result<[OperationExecutionSummary], Error>?
        private var injectedRestoreOutcome: Result<OperationItemOutcome, Error>?

        private var rawPreflightCallCount = 0
        private var rawIssueAuthorizationCallCount = 0
        private var rawExecuteCallCount = 0
        private var rawRestoreCallCount = 0
        private var rawHistoryLoadCallCount = 0

        init(inner: DeletionTransactionService) {
            self.inner = inner
        }

        var preflightCallCount: Int { lock.withLock { rawPreflightCallCount } }
        var issueAuthorizationCallCount: Int { lock.withLock { rawIssueAuthorizationCallCount } }
        var executeCallCount: Int { lock.withLock { rawExecuteCallCount } }
        var restoreCallCount: Int { lock.withLock { rawRestoreCallCount } }
        var historyLoadCallCount: Int { lock.withLock { rawHistoryLoadCallCount } }

        func resetCallCounters() {
            lock.withLock {
                rawPreflightCallCount = 0
                rawIssueAuthorizationCallCount = 0
                rawExecuteCallCount = 0
                rawRestoreCallCount = 0
                rawHistoryLoadCallCount = 0
            }
        }

        func setSuspendNextRestore(_ suspend: Bool) {
            lock.withLock {
                suspendNextRestore = suspend
                restoreEntered = false
            }
        }

        func setInjectedRestoreOutcome(_ result: Result<OperationItemOutcome, Error>?) {
            lock.withLock { injectedRestoreOutcome = result }
        }

        func setQueuedHistoryResult(_ result: Result<[OperationExecutionSummary], Error>?) {
            lock.withLock { queuedHistoryResult = result }
        }

        func staticPreflight(manifest: OperationManifest) async throws -> StaticPreflightReport {
            lock.withLock { rawPreflightCallCount += 1 }
            return try await inner.staticPreflight(manifest: manifest)
        }

        func issueAuthorization(manifest: OperationManifest, confirmation: RiskConfirmation) async throws -> DeletionAuthorization {
            lock.withLock { rawIssueAuthorizationCallCount += 1 }
            return try await inner.issueAuthorization(manifest: manifest, confirmation: confirmation)
        }

        func revokeAuthorization(authorizationID: UUID, reason: String) async {
            await inner.revokeAuthorization(authorizationID: authorizationID, reason: reason)
        }

        func execute(
            manifest: OperationManifest,
            authorization: DeletionAuthorization,
            cancellationCheck: (@Sendable () -> Bool)?
        ) async throws -> DeletionExecutionResult {
            lock.withLock { rawExecuteCallCount += 1 }
            return try await inner.execute(
                manifest: manifest,
                authorization: authorization,
                cancellationCheck: cancellationCheck
            )
        }

        func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
            let shouldSuspend = lock.withLock { () -> Bool in
                rawRestoreCallCount += 1
                return suspendNextRestore
            }
            if shouldSuspend {
                await withCheckedContinuation { cont in
                    let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                        restoreContinuation = cont
                        restoreEntered = true
                        let pending = enteredWaiters
                        enteredWaiters.removeAll()
                        return pending
                    }
                    waiters.forEach { $0.resume() }
                }
            }
            if let injected = lock.withLock({ injectedRestoreOutcome }) {
                return try injected.get()
            }
            return try await inner.restore(operationID: operationID, itemID: itemID)
        }

        func loadRecentHistory(limit: Int) async throws -> [OperationExecutionSummary] {
            let queued = lock.withLock { () -> Result<[OperationExecutionSummary], Error>? in
                rawHistoryLoadCallCount += 1
                return queuedHistoryResult
            }
            if let queued {
                return try queued.get()
            }
            return try await inner.loadRecentHistory(limit: limit)
        }

        func waitUntilRestoreEntered() async {
            await withCheckedContinuation { cont in
                let shouldResume = lock.withLock { () -> Bool in
                    if restoreEntered {
                        return true
                    }
                    enteredWaiters.append(cont)
                    return false
                }
                if shouldResume {
                    cont.resume()
                }
            }
        }

        func resumeRestore() {
            let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                let c = restoreContinuation
                restoreContinuation = nil
                return c
            }
            cont?.resume()
        }
    }

    @MainActor
    func testUndoInFlightBlocksConcurrentUndoHistoryLoadPreviewAndExecutionDeterministically() async throws {
        let env = try makeOpsEnvironment(capacitySequence: [10_000, 12_048])
        let service = SuspendingRestoreService(inner: env.service)
        let opsVM = OpsCenterViewModel(service: service, clock: { Self.baseDate })

        let path1 = "\(Self.testHome)/Library/Caches/com.example.undo/item1.cache"
        let path2 = "\(Self.testHome)/Library/Caches/com.example.undo/item2.cache"
        let path3 = "\(Self.testHome)/Library/Caches/com.example.undo/item3.cache"
        let path4 = "\(Self.testHome)/Library/Caches/com.example.undo/item4.cache"
        env.fs.putFile(path: path1, fileID: 951, size: 1024, modifiedAt: Self.baseDate)
        env.fs.putFile(path: path2, fileID: 952, size: 1024, modifiedAt: Self.baseDate)
        env.fs.putFile(path: path3, fileID: 953, size: 512, modifiedAt: Self.baseDate)
        env.fs.putFile(path: path4, fileID: 954, size: 512, modifiedAt: Self.baseDate)

        func makeCandidate(path: String, fileID: UInt64, size: Int64) -> DeletionCandidate {
            DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: fileID),
                canonicalPath: path,
                resolvedPath: path,
                fileType: .regularFile,
                logicalBytes: size,
                estimatedReclaimableBytes: size,
                modifiedAt: Self.baseDate,
                riskLevel: .r1,
                ruleID: "cache.undo.singleflight",
                isSelected: true
            )
        }

        let manifest1 = try ManifestBuilder.build(
            from: [
                makeCandidate(path: path1, fileID: 951, size: 1024),
                makeCandidate(path: path2, fileID: 952, size: 1024)
            ],
            operationType: .cleanup,
            denylist: env.denylist,
            createdAt: Self.baseDate
        )
        let manifest2 = try ManifestBuilder.build(
            from: [makeCandidate(path: path3, fileID: 953, size: 512)],
            operationType: .cleanup,
            denylist: env.denylist,
            createdAt: Self.baseDate
        )
        let manifest3 = try ManifestBuilder.build(
            from: [makeCandidate(path: path4, fileID: 954, size: 512)],
            operationType: .cleanup,
            denylist: env.denylist,
            createdAt: Self.baseDate
        )

        // 先执行第 1 笔事务（包含 2 个可撤销条目），并准备好第 2 份预览清单确认状态
        _ = await opsVM.beginPreview(for: manifest1)
        opsVM.confirmationDraft.isR1Confirmed = true
        let rawExecuted = await opsVM.confirmAndExecute()
        let executed = try XCTUnwrap(rawExecuted)
        let item1ID = manifest1.items[0].id
        let item2ID = manifest1.items[1].id

        _ = await opsVM.beginPreview(for: manifest2)
        opsVM.confirmationDraft.isR1Confirmed = true
        XCTAssertTrue(opsVM.canConfirmAndExecute)

        service.resetCallCounters()
        service.setSuspendNextRestore(true)

        let firstUndoTask = Task {
            await opsVM.undoItem(operationID: executed.id, itemID: item1ID)
        }
        await service.waitUntilRestoreEntered()

        // 撤销挂起期间：单飞互斥态为 true，并发撤销、历史刷新、新预检与事务执行全部被阻断
        XCTAssertTrue(opsVM.isUndoing)
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed.id, itemID: item1ID))
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed.id, itemID: item2ID))
        XCTAssertFalse(opsVM.canConfirmAndExecute)

        let reentrantSame = await opsVM.undoItem(operationID: executed.id, itemID: item1ID)
        let reentrantSibling = await opsVM.undoItem(operationID: executed.id, itemID: item2ID)
        XCTAssertFalse(reentrantSame)
        XCTAssertFalse(reentrantSibling)
        XCTAssertEqual(service.restoreCallCount, 1)
        XCTAssertNil(opsVM.history.first?.undoErrorByItemID[item1ID])
        XCTAssertNil(opsVM.history.first?.undoErrorByItemID[item2ID])

        await opsVM.loadPersistedHistory()
        XCTAssertEqual(service.historyLoadCallCount, 0)
        XCTAssertFalse(opsVM.isLoadingHistory)

        let previewBlocked = await opsVM.beginPreview(for: manifest3)
        XCTAssertFalse(previewBlocked)
        XCTAssertEqual(service.preflightCallCount, 0)
        if case let .previewing(activeManifest, _) = opsVM.phase {
            XCTAssertEqual(activeManifest.id, manifest2.id)
        } else {
            XCTFail("撤销进行中拒绝新预检时不得破坏既有预览阶段")
        }

        let executeBlocked = await opsVM.confirmAndExecute()
        XCTAssertNil(executeBlocked)
        XCTAssertEqual(service.issueAuthorizationCallCount, 0)
        XCTAssertEqual(service.executeCallCount, 0)
        XCTAssertTrue(opsVM.confirmationDraft.isR1Confirmed)

        // 放行首次撤销 -> 正常完成并解除所有互斥锁
        service.resumeRestore()
        let firstUndoResult = await firstUndoTask.value
        XCTAssertTrue(firstUndoResult)
        XCTAssertFalse(opsVM.isUndoing)
        XCTAssertNil(opsVM.errorMessage)
        XCTAssertEqual(opsVM.history.first?.outcomes.first(where: { $0.itemID == item1ID })?.status, .restored)
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed.id, itemID: item2ID))
        XCTAssertTrue(opsVM.canConfirmAndExecute)

        try await env.close()
    }

    @MainActor
    func testUndoStorageErrorInvalidatesLocalVerificationFailClosedUntilHistoryReverified() async throws {
        let env = try makeOpsEnvironment(capacitySequence: [10_000, 12_048])
        let service = SuspendingRestoreService(inner: env.service)
        service.setSuspendNextRestore(false)
        let opsVM = OpsCenterViewModel(service: service, clock: { Self.baseDate })

        let targetPath1 = "\(Self.testHome)/Library/Caches/com.example.undo/reverify-1.cache"
        let targetPath2 = "\(Self.testHome)/Library/Caches/com.example.undo/reverify-2.cache"
        env.fs.putFile(path: targetPath1, fileID: 960, size: 2048, modifiedAt: Self.baseDate)
        env.fs.putFile(path: targetPath2, fileID: 961, size: 1024, modifiedAt: Self.baseDate)

        func buildSingleManifest(path: String, fileID: UInt64, size: Int64) throws -> OperationManifest {
            let candidate = DeletionCandidate(
                identity: FileIdentity(volumeID: 10, fileID: fileID),
                canonicalPath: path,
                resolvedPath: path,
                fileType: .regularFile,
                logicalBytes: size,
                estimatedReclaimableBytes: size,
                modifiedAt: Self.baseDate,
                riskLevel: .r1,
                ruleID: "cache.undo.reverify",
                isSelected: true
            )
            return try ManifestBuilder.build(
                from: [candidate],
                operationType: .cleanup,
                denylist: env.denylist,
                createdAt: Self.baseDate
            )
        }

        let manifest1 = try buildSingleManifest(path: targetPath1, fileID: 960, size: 2048)
        let manifest2 = try buildSingleManifest(path: targetPath2, fileID: 961, size: 1024)

        _ = await opsVM.beginPreview(for: manifest1)
        opsVM.confirmationDraft.isR1Confirmed = true
        let rawExecuted1 = await opsVM.confirmAndExecute()
        let executed1 = try XCTUnwrap(rawExecuted1)
        let itemID1 = manifest1.items[0].id

        _ = await opsVM.beginPreview(for: manifest2)
        opsVM.confirmationDraft.isR1Confirmed = true
        let rawExecuted2 = await opsVM.confirmAndExecute()
        let executed2 = try XCTUnwrap(rawExecuted2)
        let itemID2 = manifest2.items[0].id

        XCTAssertTrue(opsVM.canUndoItem(operationID: executed1.id, itemID: itemID1))
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed2.id, itemID: itemID2))

        // 0. 白名单明确“未发生还原”的前置拦截（restoreConflict）：提示「撤销已拒绝」且不锁定其他已核验事务
        service.setInjectedRestoreOutcome(
            .failure(SpaceGuardError.restoreConflict(originalPath: targetPath1, trashPath: "/virtual-trash/conflict"))
        )
        let conflictUndo = await opsVM.undoItem(operationID: executed1.id, itemID: itemID1)
        XCTAssertFalse(conflictUndo)
        XCTAssertFalse(opsVM.isHistoryBlockedByError)
        XCTAssertTrue(opsVM.errorMessage?.contains("撤销已拒绝") == true)
        XCTAssertFalse(opsVM.errorMessage?.contains("结果待确认") == true)
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed2.id, itemID: itemID2))

        // 1. 非 storageError 的对账/结算失败（如 systemCallFailed）：无法确认底层是否已发生还原，
        // 必须区分提示为「结果待确认」，并失效全部本地核验（连带锁定另一笔事务的后续撤销）
        service.setInjectedRestoreOutcome(
            .failure(SpaceGuardError.systemCallFailed(operation: "unlink", path: env.databaseURL.path, errnoCode: EIO))
        )
        let failedUndo = await opsVM.undoItem(operationID: executed1.id, itemID: itemID1)
        XCTAssertFalse(failedUndo)
        XCTAssertFalse(opsVM.isUndoing)
        XCTAssertEqual(service.restoreCallCount, 2)
        XCTAssertTrue(opsVM.isHistoryBlockedByError)
        XCTAssertTrue(opsVM.errorMessage?.contains("结果待确认") == true)
        XCTAssertFalse(opsVM.errorMessage?.contains("撤销已拒绝") == true)
        XCTAssertTrue(opsVM.history.first(where: { $0.id == executed1.id })?.undoErrorByItemID[itemID1]?.contains("结果待确认") == true)
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed1.id, itemID: itemID1))
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed2.id, itemID: itemID2))

        let retryOp1BeforeReverify = await opsVM.undoItem(operationID: executed1.id, itemID: itemID1)
        let retryOp2BeforeReverify = await opsVM.undoItem(operationID: executed2.id, itemID: itemID2)
        XCTAssertFalse(retryOp1BeforeReverify)
        XCTAssertFalse(retryOp2BeforeReverify)
        XCTAssertEqual(service.restoreCallCount, 2)

        // 2. 真实对账日志存在未决对账记录时刷新历史 -> 仍锁定撤销且零调用 restore
        let journalURL = ReconciliationJournal.defaultURL(forDatabaseURL: env.databaseURL)
        let journal = ReconciliationJournal(journalURL: journalURL)
        try journal.markPendingReconciliation(
            operationID: executed1.id,
            itemID: itemID1,
            originalPath: targetPath1,
            state: .unresolvedUndo,
            trashPath: executed1.outcomes.first?.trashPath,
            errorReason: "模拟未决对账记录",
            at: Self.baseDate
        )
        await opsVM.loadPersistedHistory()
        XCTAssertFalse(opsVM.isHistoryBlockedByError)
        XCTAssertFalse(opsVM.canUndoItem(operationID: executed1.id, itemID: itemID1))
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed2.id, itemID: itemID2))

        let retryWhilePending = await opsVM.undoItem(operationID: executed1.id, itemID: itemID1)
        XCTAssertFalse(retryWhilePending)
        XCTAssertEqual(service.restoreCallCount, 2)

        // 3. 清除未决对账并由真实账本重新核验通过后，才恢复安全撤销能力
        try? FileManager.default.removeItem(at: journalURL)
        service.setInjectedRestoreOutcome(nil)
        await opsVM.loadPersistedHistory()
        XCTAssertTrue(opsVM.canUndoItem(operationID: executed1.id, itemID: itemID1))

        let recoveredUndo = await opsVM.undoItem(operationID: executed1.id, itemID: itemID1)
        XCTAssertTrue(recoveredUndo)
        XCTAssertNil(opsVM.errorMessage)
        XCTAssertEqual(service.restoreCallCount, 3)
        XCTAssertEqual(opsVM.history.first(where: { $0.id == executed1.id })?.outcomes.first?.status, .restored)

        try await env.close()
    }

    @MainActor
    func testControlledTransactionServiceWaitersFailFastOnTimeoutAndCleanUp() async throws {
        let controller = ControlledTransactionService()
        do {
            try await controller.waitUntilAuthorizationStarted(timeoutSeconds: 0.05)
            XCTFail("未触发授权挂起时应当按时抛出 DeterministicWaitTimeoutError")
        } catch is DeterministicWaitTimeoutError {}

        let opsVM = OpsCenterViewModel(service: controller, clock: { Self.baseDate })
        let manifest = try makeSampleManifest(fileName: "timeout-cleanup.bin", fileID: 9901)
        let preflightOK = await opsVM.beginPreview(for: manifest)
        XCTAssertTrue(preflightOK)
        opsVM.confirmationDraft.isR1Confirmed = true

        await controller.holdNextAuthorization()
        let execTask = Task { await opsVM.confirmAndExecute() }
        defer { execTask.cancel() }
        try await controller.waitUntilAuthorizationStarted(timeoutSeconds: 1.0)
        await controller.cancelPending()
        let outcome = await execTask.value
        XCTAssertNil(outcome)

        // 清理先于晚到请求进入：预置 hold 后先调用 cancelPending，随后进入的预检/授权/执行绝不消费旧 hold 或挂起（通过有界门验证并超时显式释放）
        await controller.holdNextPreflight(for: manifest.id)
        await controller.holdNextAuthorization()
        await controller.holdNextExecution()
        await controller.cancelPending()

        let lateTxLatch = ScopedWaiterLatch()
        let lateTxTask = Task { @MainActor () -> (Bool, OperationExecutionSummary?) in
            defer { lateTxLatch.signal(key: "late-tx") }
            let latePreflightOK = await opsVM.beginPreview(for: manifest)
            opsVM.confirmationDraft.isR1Confirmed = true
            let lateExecResult = await opsVM.confirmAndExecute()
            return (latePreflightOK, lateExecResult)
        }
        do {
            try await lateTxLatch.wait(
                key: "late-tx",
                description: "等待已清理事务替身晚到请求结束",
                timeoutSeconds: 1.0
            )
            let (latePreflightOK, lateExecResult) = await lateTxTask.value
            XCTAssertTrue(latePreflightOK)
            XCTAssertNil(lateExecResult)
        } catch {
            await controller.cancelPending()
            lateTxTask.cancel()
            _ = await lateTxTask.value
            throw error
        }
    }

    private actor PendingUndoTestService: CleanTransactionServicing {
        private var snapshots: [OperationExecutionSummary]
        private var restoredTargets: [(operationID: UUID, itemID: UUID)] = []

        func restoredTargetsSnapshot() -> [(operationID: UUID, itemID: UUID)] {
            restoredTargets
        }

        init(snapshots: [OperationExecutionSummary]) {
            self.snapshots = snapshots
        }

        func setSnapshots(_ next: [OperationExecutionSummary]) {
            snapshots = next
        }

        func staticPreflight(manifest: OperationManifest) async throws -> StaticPreflightReport {
            StaticPreflightReport(
                manifestID: manifest.id,
                manifestFingerprint: manifest.fingerprint,
                validatedItemCount: manifest.items.count,
                highestRiskLevel: manifest.items.map(\.riskLevel).max()
            )
        }

        func issueAuthorization(manifest: OperationManifest, confirmation: RiskConfirmation) async throws -> DeletionAuthorization {
            _ = manifest
            _ = confirmation
            throw SpaceGuardError.cancelled
        }

        func revokeAuthorization(authorizationID: UUID, reason: String) async {
            _ = authorizationID
            _ = reason
        }

        func execute(
            manifest: OperationManifest,
            authorization: DeletionAuthorization,
            cancellationCheck: (@Sendable () -> Bool)?
        ) async throws -> DeletionExecutionResult {
            _ = manifest
            _ = authorization
            _ = cancellationCheck
            throw SpaceGuardError.cancelled
        }

        func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
            restoredTargets.append((operationID: operationID, itemID: itemID))
            return OperationItemOutcome(
                itemID: itemID,
                status: .restored,
                trashPath: "/virtual-trash/restored",
                error: nil
            )
        }

        func loadRecentHistory(limit: Int) async throws -> [OperationExecutionSummary] {
            Array(snapshots.prefix(limit))
        }
    }

    @MainActor
    func testUninstallSummaryKeepsHistoryWithoutOfferingOrDispatchingUndo() async throws {
        let sample = try makeSampleManifest(fileName: "example.bin", fileID: 9910)
        let item = try XCTUnwrap(sample.items.first)
        let outcome = OperationItemOutcome(itemID: item.id, status: .completed, trashPath: "/virtual-trash/example.bin")
        for kind in OperationType.allCases {
            let manifest = OperationManifest(operationType: kind, items: [item])
            let summary = OperationExecutionSummary(
                operation: StoredOperation(manifest: manifest, status: .completed,
                                           actualFreedBytes: nil, outcomes: [outcome]),
                observedVolumeDeltaBytes: nil
            )
            let service = PendingUndoTestService(snapshots: [summary])
            let model = OpsCenterViewModel(service: service, clock: { Self.baseDate })
            await model.loadPersistedHistory()
            XCTAssertEqual(model.history.first?.outcomes, [outcome])
            XCTAssertEqual(summary.canUndo(itemID: item.id), kind != .uninstall)
            XCTAssertEqual(model.canUndoItem(operationID: manifest.id, itemID: item.id), kind != .uninstall)
            if kind == .uninstall {
                let accepted = await model.undoItem(operationID: manifest.id, itemID: item.id)
                let calls = await service.restoredTargetsSnapshot()
                XCTAssertFalse(accepted)
                XCTAssertTrue(calls.isEmpty)
                XCTAssertEqual(model.history.first?.outcomes, [outcome])
            }
        }
    }

    @MainActor
    func testPendingOperationRejectsUndoWithoutCallingRestoreOrLockingTerminalOperations() async throws {
        let pendingManifest = try makeSampleManifest(fileName: "pending-item.bin", fileID: 9911)
        let pendingItemID = pendingManifest.items[0].id
        let pendingOutcome = OperationItemOutcome(
            itemID: pendingItemID,
            status: .completed,
            trashPath: "/virtual-trash/pending-item.bin",
            error: nil
        )
        let pendingSummary = OperationExecutionSummary(
            operation: StoredOperation(
                manifest: pendingManifest,
                status: .pending,
                actualFreedBytes: nil,
                outcomes: [pendingOutcome]
            ),
            observedVolumeDeltaBytes: nil,
            pendingReconciliationRecords: []
        )

        let terminalManifest = try makeSampleManifest(fileName: "terminal-item.bin", fileID: 9912)
        let terminalItemID = terminalManifest.items[0].id
        let terminalOutcome = OperationItemOutcome(
            itemID: terminalItemID,
            status: .completed,
            trashPath: "/virtual-trash/terminal-item.bin",
            error: nil
        )
        let terminalSummary = OperationExecutionSummary(
            operation: StoredOperation(
                manifest: terminalManifest,
                status: .completed,
                actualFreedBytes: nil,
                outcomes: [terminalOutcome]
            ),
            observedVolumeDeltaBytes: nil,
            pendingReconciliationRecords: []
        )

        let service = PendingUndoTestService(snapshots: [pendingSummary, terminalSummary])
        let opsVM = OpsCenterViewModel(service: service, clock: { Self.baseDate })
        await opsVM.loadPersistedHistory()

        // 1. 整笔 pending 即使单项已完成且无未决对账，也不显示可撤销、不调用 restore、不锁住其他终态事务
        XCTAssertFalse(pendingSummary.canUndo(itemID: pendingItemID))
        XCTAssertFalse(opsVM.canUndoItem(operationID: pendingSummary.id, itemID: pendingItemID))
        XCTAssertTrue(opsVM.canUndoItem(operationID: terminalSummary.id, itemID: terminalItemID))

        let pendingUndoResult = await opsVM.undoItem(operationID: pendingSummary.id, itemID: pendingItemID)
        XCTAssertFalse(pendingUndoResult)
        let restoredAfterPending = await service.restoredTargetsSnapshot()
        XCTAssertTrue(restoredAfterPending.isEmpty, "pending 事务禁止调用 restore")
        XCTAssertFalse(opsVM.isHistoryBlockedByError)
        XCTAssertTrue(opsVM.errorMessage?.contains("pending") == true)
        XCTAssertTrue(opsVM.canUndoItem(operationID: terminalSummary.id, itemID: terminalItemID))

        // 2. 其他终态事务仍可正常撤销
        let terminalUndoResult = await opsVM.undoItem(operationID: terminalSummary.id, itemID: terminalItemID)
        XCTAssertTrue(terminalUndoResult)
        let restoredAfterTerminal = await service.restoredTargetsSnapshot()
        XCTAssertEqual(restoredAfterTerminal.count, 1)
        XCTAssertEqual(restoredAfterTerminal.first?.operationID, terminalSummary.id)
        XCTAssertEqual(restoredAfterTerminal.first?.itemID, terminalItemID)
        XCTAssertEqual(opsVM.history.first(where: { $0.id == terminalSummary.id })?.outcomes.first?.status, .restored)

        // 3. 同一笔事务推进到受支持终态且无未决对账后，清除过期 pending 提示并恢复可撤销
        let supportedTerminalStatuses: [OperationStatus] = [.partiallyCompleted, .completed, .cancelled, .failed]
        for terminalStatus in supportedTerminalStatuses {
            let singleService = PendingUndoTestService(snapshots: [pendingSummary])
            let singleVM = OpsCenterViewModel(service: singleService, clock: { Self.baseDate })
            await singleVM.loadPersistedHistory()
            XCTAssertFalse(singleVM.canUndoItem(operationID: pendingSummary.id, itemID: pendingItemID))
            _ = await singleVM.undoItem(operationID: pendingSummary.id, itemID: pendingItemID)
            XCTAssertTrue(singleVM.history.first?.undoErrorByItemID[pendingItemID]?.contains("pending") == true)

            // 3a. 无未决对账记录直接进入受支持终态 -> 自动清除过期 pending 错误并恢复可撤销
            let recoveredSummary = OperationExecutionSummary(
                operation: StoredOperation(
                    manifest: pendingManifest,
                    status: terminalStatus,
                    actualFreedBytes: nil,
                    outcomes: [pendingOutcome]
                ),
                observedVolumeDeltaBytes: nil,
                pendingReconciliationRecords: []
            )
            XCTAssertTrue(recoveredSummary.canUndo(itemID: pendingItemID))
            await singleService.setSnapshots([recoveredSummary])
            await singleVM.loadPersistedHistory()
            XCTAssertTrue(singleVM.canUndoItem(operationID: pendingSummary.id, itemID: pendingItemID))
            XCTAssertNil(singleVM.history.first?.undoErrorByItemID[pendingItemID])

            // 3b. 即使已进入终态，一旦存在未决对账记录仍必须保留对账锁
            let unresolvedRecord = ReconciliationRecord(
                operationID: pendingSummary.id,
                itemID: pendingItemID,
                originalPath: pendingManifest.items[0].canonicalPath,
                trashPath: "/virtual-trash/pending-item.bin",
                state: .unresolvedDestination,
                errorReason: "模拟未决对账",
                updatedAt: Self.baseDate
            )
            let reconciledSummary = OperationExecutionSummary(
                operation: StoredOperation(
                    manifest: pendingManifest,
                    status: terminalStatus,
                    actualFreedBytes: nil,
                    outcomes: [pendingOutcome]
                ),
                observedVolumeDeltaBytes: nil,
                pendingReconciliationRecords: [unresolvedRecord]
            )
            XCTAssertFalse(reconciledSummary.canUndo(itemID: pendingItemID))
            await singleService.setSnapshots([reconciledSummary])
            await singleVM.loadPersistedHistory()
            XCTAssertFalse(singleVM.canUndoItem(operationID: pendingSummary.id, itemID: pendingItemID))
            let blockedByReconciliation = await singleVM.undoItem(operationID: pendingSummary.id, itemID: pendingItemID)
            XCTAssertFalse(blockedByReconciliation)
            let restoredDuringReconciliation = await singleService.restoredTargetsSnapshot()
            XCTAssertTrue(restoredDuringReconciliation.isEmpty)

            // 3c. 清除未决对账记录后可正常执行撤销并清除错误提示
            await singleService.setSnapshots([recoveredSummary])
            await singleVM.loadPersistedHistory()
            XCTAssertTrue(singleVM.canUndoItem(operationID: pendingSummary.id, itemID: pendingItemID))
            let recoveredResult = await singleVM.undoItem(operationID: pendingSummary.id, itemID: pendingItemID)
            XCTAssertTrue(recoveredResult)
            let restoredAfterRecovery = await singleService.restoredTargetsSnapshot()
            XCTAssertEqual(restoredAfterRecovery.count, 1)
            XCTAssertEqual(singleVM.history.first?.outcomes.first?.status, .restored)
            XCTAssertNil(singleVM.history.first?.undoErrorByItemID[pendingItemID])
        }
    }
}
