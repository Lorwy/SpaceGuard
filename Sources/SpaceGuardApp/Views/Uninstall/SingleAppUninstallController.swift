import AppKit
import Darwin
import Foundation
import Observation
import os
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardUninstaller

/// 独立卸载页的会话。只有用户点下最终确认按钮才会签发一次授权、创建账本并调用执行器。
@MainActor
@Observable
final class SingleAppUninstallController {
    typealias Intent = SingleAppUninstallIntent
    typealias Snapshot = SelectedLocalAppPreviewController.Snapshot
    private(set) var cacheRequest: ManualCacheRemoval?
    private(set) var cacheOutcome: Intent.Outcome?
    private(set) var prompt: Intent.Confirmation?
    private(set) var outcome: Intent.Outcome?
    private(set) var diagnosis: UninstallAccessDiagnosis?
    private(set) var isSubmitting = false
    @ObservationIgnored private var intent: Intent?
    @ObservationIgnored private var worker: Task<Void, Never>?
    private let applications: URL
    private let support: URL?

    init(
        applications: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        support: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) {
        self.applications = applications
        self.support = support
    }

    func request(_ preview: SelectedLocalAppPreviewController, selectedCache: InstalledAppsListController? = nil) {
        guard !isSubmitting, outcome == nil, prompt == nil else { return }
        guard let selected = preview.snapshot, preview.confirmedLocation == selected.path, let support else {
            diagnosis = .preflightUnverified
            outcome = .notExecuted
            return
        }
        let frozen: Intent.Input
        do {
            frozen = try Self.capture(selected, applications: applications)
        } catch {
            diagnosis = .preflightFailure(error)
            outcome = .notExecuted
            return
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(60))
        let cache: ManualCacheRemoval?
        if let list = selectedCache {
            guard list.cacheGeneration == selected.generation, let frozenCache = ManualCacheRemoval(selected: selected, preview: preview.automatic, list: list,
                                                       applications: applications, deadline: limit) else {
                cacheOutcome = .notExecuted
                outcome = .notExecuted
                return
            }
            cache = frozenCache
        } else {
            cache = nil
        }
        cacheRequest = cache
        let intent = Intent(denylist: HardcodedDenylist(), observe: { [weak self, weak preview, applications] in
            guard let current = preview?.snapshot,
                  preview?.confirmedLocation == current.path, current == selected else {
                self?.diagnosis = .installationChanged
                return nil
            }
            do {
                let input = try Self.capture(current, applications: applications, frozen: frozen.manifest)
                guard input == frozen else {
                    self?.diagnosis = .installationChanged
                    return nil
                }
                return input
            } catch {
                self?.diagnosis = .preflightFailure(error)
                return nil
            }
        }, submitToSystemTrash: { [weak self, applications] input in
            let failure = OSAllocatedUnfairLock<UninstallAccessDiagnosis?>(initialState: nil)
            defer {
                if self?.intent != nil { self?.diagnosis = failure.withLock { $0 } }
            }
            return try await Self.submit(input, applications: applications, support: support, deadline: limit, cache: cache) { event in
                failure.withLock { diagnosis in
                    switch event {
                    case .installationChanged: diagnosis = .installationChanged
                    case .parentAccess(let code): diagnosis = .parentAccessFailure(errnoCode: code)
                    case .systemTrash(let error): diagnosis = .trashFailure(error)
                    }
                }
            }
        })
        self.intent = intent
        prompt = intent.requestUninstall()
        if prompt == nil { outcome = .notExecuted }
    }

    func cancel(_ confirmation: Intent.Confirmation) {
        guard prompt == confirmation else { return }
        cacheRequest = nil
        intent?.cancel(confirmation)
        intent = nil
        prompt = nil
    }

    func invalidate() {
        cacheRequest = nil
        cacheOutcome = nil
        worker?.cancel()
        intent?.invalidate()
        intent = nil
        prompt = nil
        diagnosis = nil
        outcome = nil
    }

    @discardableResult
    func confirm(_ confirmation: Intent.Confirmation) -> Task<Void, Never>? {
        guard let intent, prompt == confirmation, !isSubmitting else { return nil }
        prompt = nil
        isSubmitting = true
        let operation = Task {
            await intent.confirmMoveToSystemTrash(confirmation)
            if self.intent === intent {
                if case let .finished(result) = intent.phase {
                    if let cacheRequest, let support {
                        let cacheResult = result == .movedToSystemTrash
                            ? await Self.submitCache(cacheRequest, support: support) : Intent.Outcome.notExecuted
                        if self.intent === intent { cacheOutcome = cacheResult }
                    }
                    if self.intent === intent { outcome = result }
                } else {
                    outcome = .unknown
                }
            }
            isSubmitting = false
            worker = nil
        }
        worker = operation
        return operation
    }

    /// 只接受安装目录直属、用户拥有的普通应用。使用有界、逐层不跟随符号链接的包读取器。
    private nonisolated static func validate(_ selected: Snapshot, applications: URL) throws {
        let url = URL(fileURLWithPath: selected.path, isDirectory: true)
        let folder = url.deletingLastPathComponent().path
        let id = selected.installation.bundleID
        let blocked = SpaceGuardError.invalidPath(path: selected.path, reason: "不支持或正在运行的应用")
        guard folder == "/Applications" || folder.utf8.elementsEqual(applications.path.utf8),
              !url.lastPathComponent.hasPrefix("."), !id.lowercased().hasPrefix("com.apple."),
              id != Bundle.main.bundleIdentifier, Bundle.main.bundleURL.path != selected.path,
              !selected.path.unicodeScalars.contains(where: { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }),
              NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { throw blocked }
        let current = try PosixScopedSignalRoot.observeSelectedLocalApp(at: url)
        guard current.installation == selected.installation, current.info.bundleID.utf8.elementsEqual(id.utf8) else {
            throw SpaceGuardError.toctouMismatch(path: selected.path, reason: "应用身份已变化")
        }
        guard let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isApplicationKey]),
              values.isAliasFile == false, values.isApplication == true else { throw blocked }
    }

    private nonisolated static func capture(
        _ selected: Snapshot, applications: URL, frozen: OperationManifest? = nil
    ) throws -> Intent.Input {
        try validate(selected, applications: applications)
        let url = URL(fileURLWithPath: selected.path, isDirectory: true)
        let facts = try SingleAppTrashAdapter.inspect(url)
        let item = OperationManifestItem(
            id: frozen?.items.first?.id ?? UUID(), identity: facts.identity, canonicalPath: selected.path,
            fileType: .directory, logicalBytes: facts.bytes, modifiedAt: facts.modifiedAt, riskLevel: .r3
        )
        let manifest = frozen ?? OperationManifest(operationType: .uninstall, items: [item])
        guard manifest.items == [item] else {
            throw SpaceGuardError.toctouMismatch(path: selected.path, reason: "应用清单与当前对象不符")
        }
        let observation = Intent.Observation(
            installation: selected.installation, originalParent: facts.parent, leaf: url.lastPathComponent,
            target: .init(resolvedPath: selected.path, observedIdentity: facts.identity, observedFileType: .directory),
            eligibility: .eligible
        )
        return Intent.Input(selected: selected, observation: observation, manifest: manifest)
    }

    private nonisolated static func submit(
        _ input: Intent.Input, applications: URL, support: URL, deadline: ContinuousClock.Instant,
        cache: ManualCacheRemoval?, onFailure: @escaping @Sendable (SingleAppTrashAdapter.Failure) -> Void
    ) async throws -> Intent.Outcome {
        let manifest = input.manifest
        guard let parent = input.observation?.originalParent,
              !Task.isCancelled, ContinuousClock.now < deadline,
              cache?.valid(appMoved: false) != false else { return .notExecuted }
        let adapter = try SingleAppTrashAdapter(manifest: manifest, parent: parent, deadline: deadline, onFailure: onFailure) {
            guard cache?.valid(appMoved: false) != false else { throw SpaceGuardError.cancelled }
            try validate(input.selected, applications: applications)
        }
        return try await execute(manifest: manifest, adapter: adapter, support: support,
                                 reason: "确认仅将所选安装副本移入系统废纸篓，缓存需独立授权")
    }

    private nonisolated static func submitCache(_ cache: ManualCacheRemoval, support: URL) async -> Intent.Outcome {
        guard cache.valid(appMoved: true) else { return .notExecuted }
        do {
            return try await execute(manifest: cache.manifest, adapter: ConfirmedCacheAdapter(plan: cache), support: support,
                                     reason: "用户手动勾选并再次确认一个可能关联的缓存目录，独占归属不确定")
        } catch { return .unknown }
    }

    private nonisolated static func execute(
        manifest: OperationManifest, adapter: any TrashAdapting, support: URL, reason: String
    ) async throws -> Intent.Outcome {
        guard manifest.items.count == 1, let item = manifest.items.first else { return .notExecuted }
        let authority = AuthorizationAuthority()
        let confirmation = RiskConfirmation(
            manifest: manifest, isR1Confirmed: true, isR2ExplicitlyConfirmed: true, isR3ExtraConfirmed: true,
            r3ConfirmationReason: reason, r3ConfirmedItemCount: 1
        )
        let executor: DeletionExecutorActor
        let authorization: DeletionAuthorization
        do {
            authorization = try await authority.issue(manifest: manifest, confirmation: confirmation, ttl: 60)
            executor = try DeletionExecutorActor(
                databaseURL: database(in: support), authority: authority, trashAdapter: adapter
            )
        } catch {
            return .notExecuted
        }
        let result: DeletionExecutionResult
        do {
            result = try await executor.execute(manifest: manifest, authorization: authorization)
        } catch {
            try? await executor.close()
            return .unknown
        }
        try await executor.close()
        guard result.pendingReconciliationRecords.isEmpty, result.operation.manifest.id == manifest.id,
              result.operation.outcomes.count == 1, let record = result.operation.outcomes.first,
              record.itemID == item.id else { return .unknown }
        if record.status == .skipped { return .notExecuted }
        guard result.operation.status == .completed, record.status == .completed, record.trashPath != nil
        else { return .unknown }
        return .movedToSystemTrash
    }

    /// 复用 #21 本地持久账本；拒绝重定向、非本用户的目录或外部硬链接。
    private nonisolated static func database(in support: URL) throws -> URL {
        let failed = SpaceGuardError.storageError(reason: "无法安全准备卸载账本")
        let folder = support.appendingPathComponent("SpaceGuard-Uninstall", isDirectory: true)
        let database = folder.appendingPathComponent("operations.sqlite3")
        var info = stat()
        guard support.isFileURL, let resolved = realpath(support.path, nil) else { throw failed }
        defer { free(resolved) }
        guard String(cString: resolved).utf8.elementsEqual(support.path.utf8),
              lstat(support.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0,
              mkdir(folder.path, 0o700) == 0 || errno == EEXIST,
              lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else { throw failed }
        for suffix in ["", "-shm", "-wal", "-journal", ".reconciliation.json", ".reconciliation.json.lock"] {
            if lstat(database.path + suffix, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else { throw failed }
            } else if errno != ENOENT {
                throw failed
            }
        }
        return database
    }
}

/// 仅在应用本体成功并持久记账后构造。候选、选择与确认阶段均不持有可执行适配器。
private struct ConfirmedCacheAdapter: TrashAdapting {
    let plan: ManualCacheRemoval

    func moveToTrash(at verifiedPath: String) throws -> String {
        throw SpaceGuardError.invalidPath(path: verifiedPath, reason: "不能凭路径移除可能关联的缓存")
    }

    /// 在执行器末次挂起之后复核，系统 URL API 不提供原子源身份交换保证。
    func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        let path = plan.path
        guard plan.manifest.items == [verifiedItem], resolvedPath.utf8.elementsEqual(path.utf8),
              verifiedItem.canonicalPath.utf8.elementsEqual(path.utf8), plan.valid(appMoved: true) else {
            throw SpaceGuardError.toctouMismatch(path: path, reason: "缓存或安装覆盖变化")
        }
        var destination: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path, isDirectory: true),
                                         resultingItemURL: &destination)
        var moved = stat()
        var source = stat()
        guard let url = destination as URL?, url.isFileURL, url.host?.isEmpty != false,
              lstat(url.path, &moved) == 0, moved.st_mode & S_IFMT == S_IFDIR,
              moved.st_ino == verifiedItem.identity.fileID, UInt64(UInt32(bitPattern: moved.st_dev)) == verifiedItem.identity.volumeID,
              lstat(path, &source) != 0, errno == ENOENT else {
            throw SpaceGuardError.storageError(reason: "无法核实缓存移入结果")
        }
        return url.path
    }
}
