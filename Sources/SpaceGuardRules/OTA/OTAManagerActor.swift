import CryptoKit
import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// OTA 档案可信恢复结果。
public struct OTARecoveryResult: Sendable, Equatable {
    /// 恢复后生效的 OTA 规则包版本号（`nil` 表示已安全恢复至 `local + builtin` 基线）
    public let activeVersion: String?

    /// 若原磁盘存在损坏档案，返回其隔离取证备份路径
    public let backupArchivePath: String?

    /// 恢复后保留的防版本倒退水位线
    public let preservedWatermark: Date?

    /// 创建 OTA 恢复结果。
    public init(activeVersion: String?, backupArchivePath: String?, preservedWatermark: Date?) {
        self.activeVersion = activeVersion
        self.backupArchivePath = backupArchivePath
        self.preservedWatermark = preservedWatermark
    }
}

/// OTA 运行时只读状态快照（供宿主调度器与 UI 状态展示消费）。
public struct OTAStatusSnapshot: Sendable, Equatable {
    /// 当前生效的 OTA 规则包版本号（未启用、已过期或锁定时为 `nil`）
    public let activeVersion: String?

    /// 持久化档案中可回滚的历史版本号列表
    public let availableRollbackVersions: [String]

    /// 是否因档案损坏或一致性校验失败处于暂停切换锁定状态
    public let isArchiveLocked: Bool

    /// 锁定原因（若处于锁定状态）
    public let lockReason: String?

    /// 当前已知最高防版本倒退水位线
    public let highestPublishedAt: Date?

    /// 创建 OTA 状态快照。
    public init(
        activeVersion: String?,
        availableRollbackVersions: [String],
        isArchiveLocked: Bool,
        lockReason: String?,
        highestPublishedAt: Date?
    ) {
        self.activeVersion = activeVersion
        self.availableRollbackVersions = availableRollbackVersions
        self.isArchiveLocked = isArchiveLocked
        self.lockReason = lockReason
        self.highestPublishedAt = highestPublishedAt
    }
}

/// OTA 线上签名规则热更管理器：基于单一原子持久化档案，提供 Ed25519 验签、
/// Denylist 冲突拦截、防版本倒退、并发切换隔离、档案损坏锁定门禁、受控可信恢复、运行期过期自动失效与持久化一键回滚。
public actor OTAManagerActor {
    private let archiveStore: OTASignedArchiveStore
    private let verifier: OTASignatureVerifier
    private let validator: OTAConflictValidator
    private let builtinPack: DeclarativeRulePack
    private let localPack: DeclarativeRulePack?
    private let fetcher: any OTAFetching
    private let clock: @Sendable () -> Date
    private let ledger: FeatureLedger?
    private let beforeLedgerSyncHook: (@Sendable () async throws -> Void)?
    private let rollbackLedgerVerifyHook: (@Sendable () async throws -> Void)?

    private var archiveState: OTASignedArchiveState
    private var currentEngine: RuleEngine
    private var currentOTAPack: DeclarativeRulePack?
    private var activeExpiresAt: Date?
    private var isTransitioning: Bool = false
    private var isArchiveLocked: Bool
    private var archiveLockReason: String?
    private var observedSignedRecordWatermark: Date?

    /// 初始化 OTA 热更管理器，严格区分「首次启动档案不存在」与「档案读取失败/损坏/不一致」：
    /// - 仅当档案文件确实不存在时按空档案初始化；
    /// - 读取失败或档案索引与已签名 `manifest` 版本/水位不一致时，保留 `local + builtin` 基线并锁定切换门禁，
    ///   且绝不覆盖磁盘档案文件，直至调用方显式执行可信恢复。
    public init(
        archiveURL: URL,
        homeDirectory: String,
        publicKey: Curve25519.Signing.PublicKey,
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack? = nil,
        fetcher: any OTAFetching,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        try self.init(
            archiveURL: archiveURL,
            ledger: nil,
            beforeLedgerSyncHook: nil,
            rollbackLedgerVerifyHook: nil,
            homeDirectory: homeDirectory,
            publicKey: publicKey,
            builtinPack: builtinPack,
            localPack: localPack,
            fetcher: fetcher,
            clock: clock
        )
    }

    /// 打开并核验持久化档案与 `FeatureLedger` 版本账本的一致性（跨重启只读审计；任一不一致即 fail-closed 锁定）。
    public static func openWithLedger(
        archiveURL: URL,
        ledger: FeatureLedger,
        homeDirectory: String,
        publicKey: Curve25519.Signing.PublicKey,
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack? = nil,
        fetcher: any OTAFetching,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> OTAManagerActor {
        try await openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger,
            beforeLedgerSyncHook: nil,
            rollbackLedgerVerifyHook: nil,
            homeDirectory: homeDirectory,
            publicKey: publicKey,
            builtinPack: builtinPack,
            localPack: localPack,
            fetcher: fetcher,
            clock: clock
        )
    }

    internal static func openWithLedger(
        archiveURL: URL,
        ledger: FeatureLedger,
        beforeLedgerSyncHook: (@Sendable () async throws -> Void)? = nil,
        rollbackLedgerVerifyHook: (@Sendable () async throws -> Void)? = nil,
        homeDirectory: String,
        publicKey: Curve25519.Signing.PublicKey,
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack? = nil,
        fetcher: any OTAFetching,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> OTAManagerActor {
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            ledger: ledger,
            beforeLedgerSyncHook: beforeLedgerSyncHook,
            rollbackLedgerVerifyHook: rollbackLedgerVerifyHook,
            homeDirectory: homeDirectory,
            publicKey: publicKey,
            builtinPack: builtinPack,
            localPack: localPack,
            fetcher: fetcher,
            clock: clock
        )
        await manager.auditLedgerConsistencyOnStartup()
        return manager
    }

    private init(
        archiveURL: URL,
        ledger: FeatureLedger?,
        beforeLedgerSyncHook: (@Sendable () async throws -> Void)?,
        rollbackLedgerVerifyHook: (@Sendable () async throws -> Void)?,
        homeDirectory: String,
        publicKey: Curve25519.Signing.PublicKey,
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack?,
        fetcher: any OTAFetching,
        clock: @escaping @Sendable () -> Date
    ) throws {
        let store = OTASignedArchiveStore(archiveURL: archiveURL)
        let sigVerifier = OTASignatureVerifier(publicKey: publicKey, clock: clock)
        let conflictValidator = OTAConflictValidator(homeDirectory: homeDirectory)

        let baselineEngine = try conflictValidator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        )

        var restoredState = OTASignedArchiveState()
        var restoredEngine = baselineEngine
        var restoredPack: DeclarativeRulePack?
        var restoredExpiresAt: Date?
        var locked = false
        var lockReason: String?
        var verifiedRecordWatermark: Date?

        do {
            switch try store.load() {
            case .notFound:
                restoredState = OTASignedArchiveState()
            case let .loaded(loadedState):
                verifiedRecordWatermark = Self.maxSignedRecordPublishedAt(in: loadedState, verifier: sigVerifier)
                try Self.validateArchiveConsistency(loadedState, verifier: sigVerifier)
                restoredState = loadedState

                if let activeVersion = loadedState.activeVersion,
                   let record = loadedState.records[activeVersion],
                   let verified = Self.verifyRecord(
                       record,
                       verifier: sigVerifier,
                       validator: conflictValidator,
                       builtinPack: builtinPack,
                       localPack: localPack
                   ) {
                    restoredEngine = verified.engine
                    restoredPack = verified.bundle.pack
                    restoredExpiresAt = verified.bundle.manifest.expiresAt
                }
            }
        } catch {
            // 档案读取失败、JSON 损坏或已签名版本/水位不一致：降级至安全基线并锁定切换，绝不覆写原档案
            locked = true
            lockReason = "OTA 持久化档案不可用或一致性校验失败，已暂停切换直至可信恢复: \(error.localizedDescription)"
        }

        self.archiveStore = store
        self.verifier = sigVerifier
        self.validator = conflictValidator
        self.builtinPack = builtinPack
        self.localPack = localPack
        self.fetcher = fetcher
        self.clock = clock
        self.ledger = ledger
        self.beforeLedgerSyncHook = beforeLedgerSyncHook
        self.rollbackLedgerVerifyHook = rollbackLedgerVerifyHook
        self.archiveState = restoredState
        self.currentEngine = restoredEngine
        self.currentOTAPack = restoredPack
        self.activeExpiresAt = restoredExpiresAt
        self.isArchiveLocked = locked
        self.archiveLockReason = lockReason
        self.observedSignedRecordWatermark = locked ? verifiedRecordWatermark : nil
    }

    /// 拉取并应用最新 OTA 规则包。
    ///
    /// 执行流程：档案锁定与并发门禁检查 -> 拉取 -> Ed25519 验签与 SHA-256/有效期校验 ->
    /// 防版本倒退校验（拒绝已安装版本及 `publishedAt <= highestPublishedAt`） ->
    /// Denylist 静态冲突扫描与四层引擎试建 -> 单一档案原子提交 -> 原子切换内存引擎（免重启生效）。
    @discardableResult
    public func applyUpdate() async throws -> DeclarativeRulePack {
        try ensureWritableTransitionAllowed()
        isTransitioning = true
        defer { isTransitioning = false }

        // 提交前检查 1：预取消任务绝不触发拉取或修改状态
        try Task.checkCancellation()

        let payload: OTAFetchPayload
        do {
            payload = try await fetcher.fetchLatest()
        } catch is CancellationError {
            throw CancellationError()
        } catch SpaceGuardError.cancelled {
            // 生产端 HTTPSOTAFetcher 在调用方取消时抛出 SpaceGuardError.cancelled，在此统一为 CancellationError
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
        // 提交前检查 2：非协作拉取器返回载荷后若已取消，在验签与落盘前中止
        try Task.checkCancellation()
        let verified = try verifier.verify(payload: payload)

        if archiveState.seenVersions.contains(verified.pack.packVersion) {
            throw SpaceGuardError.invalidRulePack(
                reason: "OTA 版本 \(verified.pack.packVersion) 已安装过，拒绝重放或降级"
            )
        }
        if let highestPublished = archiveState.highestPublishedAt,
           verified.manifest.publishedAt <= highestPublished {
            throw SpaceGuardError.invalidRulePack(
                reason: "OTA 清单发布时间早于或等于当前最高已安装水位线，拒绝版本倒退"
            )
        }

        let candidateEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: verified.pack
        )

        let cleanupRules = try Self.extractCleanupRules(from: verified.rulesData, expectedPack: verified.pack)
        if let ledger {
            if try await ledger.rulePackVersion(source: .ota, version: verified.pack.packVersion) != nil {
                throw SpaceGuardError.invalidRulePack(
                    reason: "OTA 版本 \(verified.pack.packVersion) 已存在于 FeatureLedger 版本账本，拒绝重复写入或降级"
                )
            }
        }

        let record = OTASignedArchiveRecord(
            manifestData: payload.manifestData,
            rulesData: verified.rulesData,
            signatureData: verified.signatureEd25519
        )

        var nextState = archiveState
        nextState.activeVersion = verified.pack.packVersion
        nextState.rollbackStack.append(verified.pack.packVersion)
        nextState.seenVersions.insert(verified.pack.packVersion)
        nextState.records[verified.pack.packVersion] = record
        if let highestPublished = nextState.highestPublishedAt {
            nextState.highestPublishedAt = max(highestPublished, verified.manifest.publishedAt)
        } else {
            nextState.highestPublishedAt = verified.manifest.publishedAt
        }

        // 提交前检查 3：在任何不可逆落盘前拦截取消，落盘后绝不再响应取消以保证双写同步完整
        try Task.checkCancellation()
        try ensureUnexpiredBeforeWrite(verified.manifest.expiresAt)
        try archiveStore.save(nextState)

        if let ledger {
            do {
                if let beforeLedgerSyncHook {
                    try await beforeLedgerSyncHook()
                }
                let packVersionRecord = RulePackVersion(
                    version: verified.pack.packVersion,
                    source: .ota,
                    signatureEd25519: verified.signatureEd25519,
                    installedAt: clock(),
                    isActive: true,
                    rollbackEligible: true
                )
                try await ledger.storeRulePack(packVersionRecord, rules: cleanupRules)
            } catch {
                archiveState = nextState
                enterLedgerDivergenceLock(
                    reason: "OTA 档案已写入但 FeatureLedger 同步失败，已锁定切换直至可信恢复: \(error.localizedDescription)",
                    observedWatermark: nextState.highestPublishedAt
                )
                throw SpaceGuardError.storageError(
                    reason: "OTA 档案与 FeatureLedger 双写不一致，已锁定切换: \(error.localizedDescription)"
                )
            }
        }

        archiveState = nextState
        currentEngine = candidateEngine
        currentOTAPack = verified.pack
        activeExpiresAt = verified.manifest.expiresAt

        return verified.pack
    }

    /// 一键回滚至最近一个仍通过完整验签、未过期且通过 Denylist 校验的历史 OTA 版本；
    /// 若无有效历史版本，则停用 OTA 并原子提交回退至 `local + builtin` 基线。
    /// - Returns: 回滚后生效的 OTA 版本号；若回退至无 OTA 基线则返回 `nil`。
    @discardableResult
    public func rollbackToPrevious() async throws -> String? {
        try ensureWritableTransitionAllowed()
        isTransitioning = true
        defer { isTransitioning = false }

        // 提交前检查 1：预取消任务绝不触发缓存淘汰、查账或状态变更
        try Task.checkCancellation()

        evictExpiredOTACacheIfNeeded()

        let currentVersion = archiveState.activeVersion
        let candidateVersions: [String]
        if let currentVersion,
           let idx = archiveState.rollbackStack.lastIndex(of: currentVersion) {
            candidateVersions = Array(archiveState.rollbackStack.prefix(idx)).reversed()
        } else {
            candidateVersions = archiveState.rollbackStack.filter { $0 != currentVersion }.reversed()
        }

        for targetVersion in candidateVersions {
            try Task.checkCancellation()
            guard let record = archiveState.records[targetVersion],
                  let verified = Self.verifyRecord(
                      record,
                      expectedVersion: targetVersion,
                      verifier: verifier,
                      validator: validator,
                      builtinPack: builtinPack,
                      localPack: localPack
                  ) else {
                continue
            }

            if let ledger {
                try await verifyRollbackTargetInLedger(
                    version: targetVersion,
                    archiveRecord: record,
                    in: ledger
                )
            }

            var nextState = archiveState
            nextState.activeVersion = targetVersion
            if let idx = nextState.rollbackStack.lastIndex(of: targetVersion) {
                nextState.rollbackStack = Array(nextState.rollbackStack.prefix(idx + 1))
            }
            // 提交前检查 2：首次落盘前拦截取消；落盘后保持双写完整语义
            try Task.checkCancellation()
            guard clock() < verified.bundle.manifest.expiresAt else { continue }
            try archiveStore.save(nextState)

            if let ledger {
                do {
                    if let beforeLedgerSyncHook {
                        try await beforeLedgerSyncHook()
                    }
                    try await ledger.recordRulePackRollback(source: .ota, to: targetVersion)
                } catch {
                    archiveState = nextState
                    enterLedgerDivergenceLock(
                        reason: "OTA 回滚已写入档案但 FeatureLedger 同步失败，已锁定切换直至可信恢复: \(error.localizedDescription)",
                        observedWatermark: nextState.highestPublishedAt
                    )
                    throw SpaceGuardError.storageError(
                        reason: "OTA 回滚双写不一致，已锁定切换: \(error.localizedDescription)"
                    )
                }
            }

            archiveState = nextState
            currentEngine = verified.engine
            currentOTAPack = verified.bundle.pack
            activeExpiresAt = verified.bundle.manifest.expiresAt
            return targetVersion
        }

        let baselineEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        )
        var nextState = archiveState
        nextState.activeVersion = nil
        nextState.rollbackStack = []
        // 基线回退首次落盘前拦截取消；落盘后保持双写完整语义
        try Task.checkCancellation()
        try archiveStore.save(nextState)

        if let ledger {
            do {
                if let beforeLedgerSyncHook {
                    try await beforeLedgerSyncHook()
                }
                try await ledger.deactivateRulePack(source: .ota)
            } catch {
                archiveState = nextState
                enterLedgerDivergenceLock(
                    reason: "OTA 基线回退已写入档案但 FeatureLedger 停用失败，已锁定切换直至可信恢复: \(error.localizedDescription)",
                    observedWatermark: nextState.highestPublishedAt
                )
                throw SpaceGuardError.storageError(
                    reason: "OTA 基线回退双写不一致，已锁定切换: \(error.localizedDescription)"
                )
            }
        }

        archiveState = nextState
        currentEngine = baselineEngine
        currentOTAPack = nil
        activeExpiresAt = nil
        return nil
    }

    /// 回滚至指定的历史 OTA 版本。必须重新通过完整验签、版本核对、有效期检查与 Denylist 冲突扫描，否则拒绝回滚。
    public func rollback(to targetVersion: String) async throws {
        try ensureWritableTransitionAllowed()
        isTransitioning = true
        defer { isTransitioning = false }

        // 提交前检查 1：预取消任务绝不触发验签、查账或状态变更
        try Task.checkCancellation()

        guard let record = archiveState.records[targetVersion] else {
            throw SpaceGuardError.invalidRulePack(reason: "目标回滚版本 \(targetVersion) 不存在于持久化档案")
        }

        let payload = OTAFetchPayload(
            manifestData: record.manifestData,
            rulesData: record.rulesData,
            signatureData: record.signatureData
        )
        let verified = try verifier.verify(payload: payload)
        guard verified.manifest.packVersion == targetVersion else {
            throw SpaceGuardError.invalidRulePack(reason: "档案索引版本 \(targetVersion) 与已签名清单版本不一致")
        }

        let candidateEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: verified.pack
        )

        if let ledger {
            try await verifyRollbackTargetInLedger(
                version: targetVersion,
                archiveRecord: record,
                in: ledger
            )
        }

        var nextState = archiveState
        nextState.activeVersion = targetVersion
        if let idx = nextState.rollbackStack.lastIndex(of: targetVersion) {
            nextState.rollbackStack = Array(nextState.rollbackStack.prefix(idx + 1))
        } else {
            nextState.rollbackStack.append(targetVersion)
        }
        // 提交前检查 2：首次落盘前拦截取消；落盘后保持双写完整语义
        try Task.checkCancellation()
        try ensureUnexpiredBeforeWrite(verified.manifest.expiresAt)
        try archiveStore.save(nextState)

        if let ledger {
            do {
                if let beforeLedgerSyncHook {
                    try await beforeLedgerSyncHook()
                }
                try await ledger.recordRulePackRollback(source: .ota, to: targetVersion)
            } catch {
                archiveState = nextState
                enterLedgerDivergenceLock(
                    reason: "OTA 指定版本回滚已写入档案但 FeatureLedger 同步失败，已锁定切换直至可信恢复: \(error.localizedDescription)",
                    observedWatermark: nextState.highestPublishedAt
                )
                throw SpaceGuardError.storageError(
                    reason: "OTA 指定版本回滚双写不一致，已锁定切换: \(error.localizedDescription)"
                )
            }
        }

        archiveState = nextState
        currentEngine = candidateEngine
        currentOTAPack = verified.pack
        activeExpiresAt = verified.manifest.expiresAt
    }

    /// 使用当前生效的四层规则引擎对扫描观察结果进行分类。
    /// 调用前自动核查活跃 OTA 有效期，一旦过期立即失效并退回 `local + builtin` 基线。
    public func classify(_ observation: RuleObservation) -> RuleClassification {
        evictExpiredOTACacheIfNeeded()
        return currentEngine.classify(observation)
    }

    /// 只取已验证的内存活动包。显式回滚到低于水位的旧版仍可照常分类，但不扩展缓存发现。
    func activeDiscoverySnapshot() -> (pack: DeclarativeRulePack, expiry: Date, home: String, engine: RuleEngine)? {
        guard !isTransitioning, !isArchiveLocked else { return nil }
        evictExpiredOTACacheIfNeeded()
        guard let pack = currentOTAPack, pack.source == .ota,
              archiveState.activeVersion == pack.packVersion, let expiry = activeExpiresAt,
              let record = archiveState.records[pack.packVersion],
              let manifest = try? JSONDecoder().decode(OTAManifest.self, from: record.manifestData),
              manifest.packVersion == pack.packVersion, manifest.expiresAt == expiry,
              manifest.publishedAt == archiveState.highestPublishedAt else { return nil }
        let now = clock()
        guard manifest.publishedAt <= now, now < expiry else { return nil }
        return (pack, expiry, validator.homeDirectory, currentEngine)
    }

    /// 返回当前生效的 OTA 规则包版本号；未启用、已过期失效或档案锁定时返回 `nil`。
    public func activeOTAVersion() -> String? {
        evictExpiredOTACacheIfNeeded()
        return currentOTAPack?.packVersion
    }

    /// 返回当前持久化档案中记录的可回滚 OTA 版本历史栈（按激活顺序排列）。
    public func availableRollbackVersions() -> [String] {
        archiveState.rollbackStack
    }

    /// 返回当前是否因档案不可用或校验不一致而处于暂停切换锁定状态。
    public func isArchivePausedForRecovery() -> Bool {
        isArchiveLocked
    }

    /// 返回当前 OTA 状态快照（自动处理运行期缓存过期失效；锁定态下档案水位视为未知并返回 `nil`）。
    public func currentStatusSnapshot() -> OTAStatusSnapshot {
        evictExpiredOTACacheIfNeeded()
        return OTAStatusSnapshot(
            activeVersion: currentOTAPack?.packVersion,
            availableRollbackVersions: archiveState.rollbackStack,
            isArchiveLocked: isArchiveLocked,
            lockReason: archiveLockReason,
            highestPublishedAt: isArchiveLocked ? nil : archiveState.highestPublishedAt
        )
    }

    /// 受控恢复策略（基线模式）：仅当档案处于锁定状态且调用方提供可信防倒退水位下限时才允许执行；
    /// 缺失可信下限或 `FeatureLedger` 不可用时保持锁定并拒绝修改原档案。
    @discardableResult
    public func recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: Date?) async throws -> OTARecoveryResult {
        try ensureRecoveryAllowed()
        isTransitioning = true
        defer { isTransitioning = false }

        let effectiveWatermark = try resolveTrustedRecoveryFloor(trustedMinimumPublishedAt)
        let baselineEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        )
        let cleanState = OTASignedArchiveState(
            schemaVersion: 1,
            activeVersion: nil,
            rollbackStack: [],
            highestPublishedAt: effectiveWatermark,
            seenVersions: [],
            records: [:]
        )

        if let ledger {
            if let beforeLedgerSyncHook {
                try await beforeLedgerSyncHook()
            }
            try await ledger.deactivateRulePack(source: .ota)
        }

        let backupURL = try archiveStore.backupCorruptedArchiveIfPresent(suffix: UUID().uuidString)
        try archiveStore.save(cleanState)

        archiveState = cleanState
        currentEngine = baselineEngine
        currentOTAPack = nil
        activeExpiresAt = nil
        isArchiveLocked = false
        archiveLockReason = nil
        observedSignedRecordWatermark = nil

        return OTARecoveryResult(
            activeVersion: nil,
            backupArchivePath: backupURL?.path,
            preservedWatermark: effectiveWatermark
        )
    }

    /// 受控恢复策略（已验签包模式）：仅当档案处于锁定状态且调用方提供可信防倒退水位下限时才允许执行；
    /// 必须先通过水位下限、Ed25519 验签与 Denylist 冲突扫描后才备份并解除锁定，否则保持锁定且原损坏档案不动。
    @discardableResult
    public func recoverLockedArchive(
        with payload: OTAFetchPayload,
        trustedMinimumPublishedAt: Date?
    ) async throws -> OTARecoveryResult {
        try ensureRecoveryAllowed()
        isTransitioning = true
        defer { isTransitioning = false }

        let effectiveWatermark = try resolveTrustedRecoveryFloor(trustedMinimumPublishedAt)
        let verified = try verifier.verify(payload: payload)
        guard verified.manifest.publishedAt > effectiveWatermark else {
            throw SpaceGuardError.invalidRulePack(
                reason: "用于可信恢复的 OTA 清单发布时间早于或等于可信防倒退水位下限，拒绝降级恢复"
            )
        }

        let candidateEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: verified.pack
        )
        let cleanupRules = try Self.extractCleanupRules(from: verified.rulesData, expectedPack: verified.pack)
        if let ledger {
            if try await ledger.rulePackVersion(source: .ota, version: verified.pack.packVersion) != nil {
                throw SpaceGuardError.invalidRulePack(
                    reason: "用于可信恢复的 OTA 版本 \(verified.pack.packVersion) 已存在于 FeatureLedger 版本账本，拒绝恢复写入"
                )
            }
        }

        let record = OTASignedArchiveRecord(
            manifestData: payload.manifestData,
            rulesData: verified.rulesData,
            signatureData: verified.signatureEd25519
        )
        let nextState = OTASignedArchiveState(
            schemaVersion: 1,
            activeVersion: verified.pack.packVersion,
            rollbackStack: [verified.pack.packVersion],
            highestPublishedAt: verified.manifest.publishedAt,
            seenVersions: [verified.pack.packVersion],
            records: [verified.pack.packVersion: record]
        )

        try Task.checkCancellation()
        try ensureUnexpiredBeforeWrite(verified.manifest.expiresAt)
        let backupURL = try archiveStore.backupCorruptedArchiveIfPresent(suffix: UUID().uuidString)
        try archiveStore.save(nextState)

        if let ledger {
            do {
                if let beforeLedgerSyncHook {
                    try await beforeLedgerSyncHook()
                }
                let packVersionRecord = RulePackVersion(
                    version: verified.pack.packVersion,
                    source: .ota,
                    signatureEd25519: verified.signatureEd25519,
                    installedAt: clock(),
                    isActive: true,
                    rollbackEligible: true
                )
                try await ledger.storeRulePack(packVersionRecord, rules: cleanupRules)
            } catch {
                archiveState = nextState
                enterLedgerDivergenceLock(
                    reason: "OTA 恢复档案已写入但 FeatureLedger 同步失败，保持锁定直至账本对齐: \(error.localizedDescription)",
                    observedWatermark: verified.manifest.publishedAt
                )
                throw SpaceGuardError.storageError(
                    reason: "OTA 可信恢复双写不一致，保持锁定: \(error.localizedDescription)"
                )
            }
        }

        archiveState = nextState
        currentEngine = candidateEngine
        currentOTAPack = verified.pack
        activeExpiresAt = verified.manifest.expiresAt
        isArchiveLocked = false
        archiveLockReason = nil
        observedSignedRecordWatermark = nil

        return OTARecoveryResult(
            activeVersion: verified.pack.packVersion,
            backupArchivePath: backupURL?.path,
            preservedWatermark: verified.manifest.publishedAt
        )
    }

    // MARK: - 内部门禁、一致性核对与过期失效辅助

    private func auditLedgerConsistencyOnStartup() async {
        guard !isArchiveLocked, let ledger else {
            return
        }

        do {
            let activeInLedger = try await ledger.activeRulePack(source: .ota)

            guard activeInLedger?.version == archiveState.activeVersion else {
                enterLedgerDivergenceLock(
                    reason: "OTA 档案活跃版本（\(archiveState.activeVersion ?? "nil")）与 FeatureLedger（\(activeInLedger?.version ?? "nil")）不一致，已锁定切换",
                    observedWatermark: archiveState.highestPublishedAt
                )
                return
            }

            if let activeVersion = archiveState.activeVersion {
                guard let record = archiveState.records[activeVersion],
                      activeInLedger?.isActive == true else {
                    enterLedgerDivergenceLock(
                        reason: "OTA 活跃版本 \(activeVersion) 缺少有效档案或账本活跃标志不一致，已锁定切换",
                        observedWatermark: archiveState.highestPublishedAt
                    )
                    return
                }
                try await verifyLedgerMatchesArchiveRecord(
                    version: activeVersion,
                    archiveRecord: record,
                    in: ledger
                )
            }

            for stackVersion in archiveState.rollbackStack where stackVersion != archiveState.activeVersion {
                guard let archiveRecord = archiveState.records[stackVersion] else {
                    enterLedgerDivergenceLock(
                        reason: "OTA 回滚栈版本 \(stackVersion) 在持久化档案中缺失，已锁定切换",
                        observedWatermark: archiveState.highestPublishedAt
                    )
                    return
                }
                try await verifyLedgerMatchesArchiveRecord(
                    version: stackVersion,
                    archiveRecord: archiveRecord,
                    in: ledger
                )
            }
        } catch {
            enterLedgerDivergenceLock(
                reason: "启动核验 FeatureLedger OTA 版本账本失败，已锁定切换: \(error.localizedDescription)",
                observedWatermark: archiveState.highestPublishedAt
            )
        }
    }

    /// 在回滚首次落盘前核对目标版本在 `FeatureLedger` 中的内容与签名一致性。
    /// 仅显式取消信号（`CancellationError`、`SpaceGuardError.cancelled` 或等待前后协作检查 `Task.checkCancellation()`）
    /// 收敛为 `CancellationError` 且不触发分歧锁；真实账本校验失败即使伴随取消仍保留原有诊断并锁定。
    private func verifyRollbackTargetInLedger(
        version targetVersion: String,
        archiveRecord: OTASignedArchiveRecord,
        in ledger: FeatureLedger
    ) async throws {
        try Task.checkCancellation()
        do {
            try await verifyLedgerMatchesArchiveRecord(
                version: targetVersion,
                archiveRecord: archiveRecord,
                in: ledger,
                onLedgerWait: rollbackLedgerVerifyHook
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch SpaceGuardError.cancelled {
            throw CancellationError()
        } catch {
            enterLedgerDivergenceLock(
                reason: "回滚目标版本 \(targetVersion) 的 FeatureLedger 规则内容或签名与档案不一致，已锁定切换: \(error.localizedDescription)",
                observedWatermark: archiveState.highestPublishedAt
            )
            throw error
        }
        try Task.checkCancellation()
    }

    private func verifyLedgerMatchesArchiveRecord(
        version: String,
        archiveRecord: OTASignedArchiveRecord,
        in ledger: FeatureLedger,
        onLedgerWait: (@Sendable () async throws -> Void)? = nil
    ) async throws {
        guard let ledgerVersion = try await ledger.rulePackVersion(source: .ota, version: version),
              ledgerVersion.rollbackEligible,
              ledgerVersion.signatureEd25519 == archiveRecord.signatureData else {
            throw SpaceGuardError.storageError(
                reason: "OTA 版本 \(version) 在 FeatureLedger 中缺失、无回滚资格或签名字节不一致"
            )
        }

        if let onLedgerWait {
            try await onLedgerWait()
            try Task.checkCancellation()
        }

        let parsedPack = try RulePackParser.parse(archiveRecord.rulesData, source: .ota)
        let expectedRules = try Self.extractCleanupRules(from: archiveRecord.rulesData, expectedPack: parsedPack)
        let storedRules = try await ledger.cleanupRules(source: .ota, version: version)

        guard storedRules.count == expectedRules.count else {
            throw SpaceGuardError.storageError(
                reason: "OTA 版本 \(version) 的 CleanupRule 数量（\(storedRules.count)）与签名档案（\(expectedRules.count)）不一致"
            )
        }

        var storedByID: [String: CleanupRule] = [:]
        storedByID.reserveCapacity(storedRules.count)
        for stored in storedRules {
            if storedByID.updateValue(stored, forKey: stored.id) != nil {
                throw SpaceGuardError.storageError(
                    reason: "OTA 版本 \(version) 的 FeatureLedger 规则存在重复或规范等价的 id（\(stored.id)）"
                )
            }
        }

        for expected in expectedRules {
            guard let stored = storedByID[expected.id] else {
                throw SpaceGuardError.storageError(
                    reason: "OTA 版本 \(version) 的 FeatureLedger 缺失规则 \(expected.id)"
                )
            }
            guard stored.enabled == expected.enabled else {
                throw SpaceGuardError.storageError(
                    reason: "OTA 版本 \(version) 规则 \(expected.id) 的 enabled 状态（\(stored.enabled)）与预期不一致"
                )
            }
            let expectedCanonical = try Self.canonicalizeRuleDefinitionJSON(expected.definitionJSON)
            let storedCanonical = try Self.canonicalizeRuleDefinitionJSON(stored.definitionJSON)
            guard expectedCanonical == storedCanonical else {
                throw SpaceGuardError.storageError(
                    reason: "OTA 版本 \(version) 规则 \(expected.id) 的正文定义与已签名档案不一致"
                )
            }
        }
    }

    private static func canonicalizeRuleDefinitionJSON(_ definitionJSON: String) throws -> Data {
        let obj = try JSONSerialization.jsonObject(with: Data(definitionJSON.utf8))
        guard let dict = obj as? [String: Any] else {
            throw SpaceGuardError.invalidRulePack(reason: "CleanupRule 定义不是合法 JSON 对象")
        }
        return try JSONSerialization.data(
            withJSONObject: dict,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    private func enterLedgerDivergenceLock(reason: String, observedWatermark: Date?) {
        if let baselineEngine = try? validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        ) {
            currentEngine = baselineEngine
        }
        currentOTAPack = nil
        activeExpiresAt = nil
        isArchiveLocked = true
        archiveLockReason = reason
        observedSignedRecordWatermark = Self.maxDate(observedSignedRecordWatermark, observedWatermark)
    }

    private static func extractCleanupRules(
        from rulesData: Data,
        expectedPack: DeclarativeRulePack
    ) throws -> [CleanupRule] {
        guard let root = try JSONSerialization.jsonObject(with: rulesData) as? [String: Any],
              let rawRules = root["rules"] as? [[String: Any]] else {
            throw SpaceGuardError.invalidRulePack(reason: "无法从已签名 OTA rulesData 提取规则数组")
        }

        var result: [CleanupRule] = []
        result.reserveCapacity(rawRules.count)
        for ruleObj in rawRules {
            guard let id = ruleObj["id"] as? String, !id.isEmpty else {
                throw SpaceGuardError.invalidRulePack(reason: "OTA 规则定义缺少有效 id")
            }
            let encoded = try JSONSerialization.data(
                withJSONObject: ruleObj,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            guard let definitionJSON = String(data: encoded, encoding: .utf8) else {
                throw SpaceGuardError.invalidRulePack(reason: "OTA 规则 JSON 无法编码为 UTF-8")
            }
            result.append(CleanupRule(id: id, definitionJSON: definitionJSON, enabled: true))
        }

        let expectedIDs = Set(expectedPack.rules.map(\.id))
        let extractedIDs = Set(result.map(\.id))
        guard result.count == expectedPack.rules.count, extractedIDs == expectedIDs else {
            throw SpaceGuardError.invalidRulePack(reason: "提取的 CleanupRule 集合与已解析 OTA 规则包不一致")
        }
        return result
    }

    private func ensureRecoveryAllowed() throws {
        guard isArchiveLocked else {
            throw SpaceGuardError.invalidRulePack(reason: "当前 OTA 档案未处于锁定暂停状态，拒绝执行锁定恢复")
        }
        guard !isTransitioning else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 状态正在切换中，拒绝并发恢复")
        }
    }

    private func resolveTrustedRecoveryFloor(_ trustedMinimumPublishedAt: Date?) throws -> Date {
        guard let externalFloor = trustedMinimumPublishedAt,
              externalFloor.timeIntervalSince1970.isFinite else {
            throw SpaceGuardError.invalidRulePack(
                reason: "无法建立可信防版本倒退水位下限，保持档案锁定并拒绝恢复"
            )
        }
        return Self.maxDate(externalFloor, observedSignedRecordWatermark) ?? externalFloor
    }

    private static func maxSignedRecordPublishedAt(
        in state: OTASignedArchiveState,
        verifier: OTASignatureVerifier
    ) -> Date? {
        var highest: Date?
        for record in state.records.values {
            let payload = OTAFetchPayload(
                manifestData: record.manifestData,
                rulesData: record.rulesData,
                signatureData: record.signatureData
            )
            guard let verified = try? verifier.verify(payload: payload, enforceExpiration: false) else {
                continue
            }
            highest = maxDate(highest, verified.manifest.publishedAt)
        }
        return highest
    }

    private static func maxDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (l?, r?): return max(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    private func ensureWritableTransitionAllowed() throws {
        guard !isArchiveLocked else {
            throw SpaceGuardError.invalidRulePack(
                reason: archiveLockReason ?? "OTA 档案不可用或校验不一致，已暂停切换直至可信恢复"
            )
        }
        guard !isTransitioning else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 状态正在切换中，拒绝并发修改")
        }
    }

    /// 验签后可能等待查账。仅在首次写入前复核，不中断已开始的档案与账本同步。
    private func ensureUnexpiredBeforeWrite(_ expiresAt: Date) throws {
        guard clock() < expiresAt else {
            throw SpaceGuardError.signatureVerificationFailed(reason: "OTA 规则包已过期")
        }
    }

    /// 每次生效或读取前检查当前缓存的 OTA 包是否已过期；一旦超过 `expiresAt` 立即使内存缓存失效。
    private func evictExpiredOTACacheIfNeeded() {
        guard currentOTAPack != nil else { return }
        if let expiresAt = activeExpiresAt, clock() < expiresAt {
            return
        }
        if let baselineEngine = try? validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        ) {
            currentEngine = baselineEngine
        }
        currentOTAPack = nil
        activeExpiresAt = nil
    }

    /// 加载时全局核对档案索引、`rollbackStack`、`activeVersion`、已签名 `OTAManifest` 与防倒退水位的一致性。
    private static func validateArchiveConsistency(
        _ state: OTASignedArchiveState,
        verifier: OTASignatureVerifier
    ) throws {
        for (keyVersion, record) in state.records {
            let payload = OTAFetchPayload(
                manifestData: record.manifestData,
                rulesData: record.rulesData,
                signatureData: record.signatureData
            )
            let verified = try verifier.verify(payload: payload, enforceExpiration: false)
            guard verified.manifest.packVersion == keyVersion else {
                throw SpaceGuardError.storageError(
                    reason: "档案索引版本 (\(keyVersion)) 与已签名清单版本 (\(verified.manifest.packVersion)) 不一致"
                )
            }
            guard state.seenVersions.contains(verified.manifest.packVersion) else {
                throw SpaceGuardError.storageError(
                    reason: "档案已签名版本 \(verified.manifest.packVersion) 缺失于 seenVersions"
                )
            }
            guard let highestPublished = state.highestPublishedAt,
                  verified.manifest.publishedAt <= highestPublished else {
                throw SpaceGuardError.storageError(
                    reason: "档案防倒退水位线低于已签名清单发布时间"
                )
            }
        }

        if let activeVersion = state.activeVersion, state.records[activeVersion] == nil {
            throw SpaceGuardError.storageError(reason: "档案活跃版本 \(activeVersion) 缺少对应签名记录")
        }
        for stackVersion in state.rollbackStack where state.records[stackVersion] == nil {
            throw SpaceGuardError.storageError(reason: "档案回滚栈版本 \(stackVersion) 缺少对应签名记录")
        }
    }

    /// 对档案中保存的完整签名材料执行重验签、可选版本核对、有效期检查与 Denylist 冲突扫描。
    private static func verifyRecord(
        _ record: OTASignedArchiveRecord,
        expectedVersion: String? = nil,
        verifier: OTASignatureVerifier,
        validator: OTAConflictValidator,
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack?
    ) -> (bundle: VerifiedOTABundle, engine: RuleEngine)? {
        let payload = OTAFetchPayload(
            manifestData: record.manifestData,
            rulesData: record.rulesData,
            signatureData: record.signatureData
        )
        guard let verified = try? verifier.verify(payload: payload) else {
            return nil
        }
        if let expectedVersion, verified.manifest.packVersion != expectedVersion {
            return nil
        }
        guard let engine = try? validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: verified.pack
        ) else {
            return nil
        }
        return (verified, engine)
    }
}
