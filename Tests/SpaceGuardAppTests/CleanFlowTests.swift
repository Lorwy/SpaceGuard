import AppKit
import CryptoKit
import Foundation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardRules
import SpaceGuardStorage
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

private actor ControlledTransactionService: CleanTransactionServicing {
    private var heldPreflightManifestIDs: Set<UUID> = []
    private var preflightContinuations: [UUID: CheckedContinuation<StaticPreflightReport, Error>] = [:]
    private var preflightWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var preflightCounts: [UUID: Int] = [:]

    private var shouldHoldAuthorization = false
    private var authContinuation: CheckedContinuation<DeletionAuthorization, Error>?
    private var authStartedWaiter: CheckedContinuation<Void, Never>?
    private var fixedAuthorization: DeletionAuthorization?
    private var revokedIDs: [UUID] = []

    private var shouldHoldExecution = false
    private var execContinuation: CheckedContinuation<DeletionExecutionResult, Error>?
    private var execStartedWaiter: CheckedContinuation<Void, Never>?
    private var latestCancellationCheck: (@Sendable () -> Bool)?
    private var execCount = 0

    func holdNextPreflight(for manifestID: UUID) {
        heldPreflightManifestIDs.insert(manifestID)
    }

    func waitUntilPreflightStarted(for manifestID: UUID) async {
        if preflightContinuations[manifestID] != nil { return }
        await withCheckedContinuation { continuation in
            preflightWaiters[manifestID] = continuation
        }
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
        shouldHoldAuthorization = true
    }

    func waitUntilAuthorizationStarted() async {
        if authContinuation != nil { return }
        await withCheckedContinuation { continuation in
            authStartedWaiter = continuation
        }
    }

    func resumeHeldAuthorization(with result: Result<DeletionAuthorization, Error>) {
        guard let continuation = authContinuation else { return }
        authContinuation = nil
        continuation.resume(with: result)
    }

    func holdNextExecution() {
        shouldHoldExecution = true
    }

    func waitUntilExecutionStarted() async {
        if execContinuation != nil { return }
        await withCheckedContinuation { continuation in
            execStartedWaiter = continuation
        }
    }

    func resumeHeldExecution(with result: Result<DeletionExecutionResult, Error>) {
        guard let continuation = execContinuation else { return }
        execContinuation = nil
        continuation.resume(with: result)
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
            return try await withCheckedThrowingContinuation { continuation in
                preflightContinuations[manifest.id] = continuation
                preflightWaiters.removeValue(forKey: manifest.id)?.resume()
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
            return try await withCheckedThrowingContinuation { continuation in
                authContinuation = continuation
                authStartedWaiter?.resume()
                authStartedWaiter = nil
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
            return try await withCheckedThrowingContinuation { continuation in
                execContinuation = continuation
                execStartedWaiter?.resume()
                execStartedWaiter = nil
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
        await controller.waitUntilPreflightStarted(for: manifestA.id)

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
        await controller.waitUntilPreflightStarted(for: manifestA.id)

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
        await controller.waitUntilExecutionStarted()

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
        await controller.waitUntilAuthorizationStarted()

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
}
