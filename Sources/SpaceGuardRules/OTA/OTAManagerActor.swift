import CryptoKit
import Foundation
import SpaceGuardCore

/// OTA 线上签名规则热更管理器：基于单一原子持久化档案，提供 Ed25519 验签、
/// Denylist 冲突拦截、防版本倒退、并发切换隔离、运行期过期自动失效与持久化一键回滚。
public actor OTAManagerActor {
    private let archiveStore: OTASignedArchiveStore
    private let verifier: OTASignatureVerifier
    private let validator: OTAConflictValidator
    private let builtinPack: DeclarativeRulePack
    private let localPack: DeclarativeRulePack?
    private let fetcher: any OTAFetching
    private let clock: @Sendable () -> Date

    private var archiveState: OTASignedArchiveState
    private var currentEngine: RuleEngine
    private var currentOTAPack: DeclarativeRulePack?
    private var activeExpiresAt: Date?
    private var isTransitioning: Bool = false

    /// 初始化 OTA 热更管理器，并从单一持久化档案恢复当前生效的 OTA 规则包。
    /// 启动恢复时会对活跃包重新执行完整 Ed25519 验签、SHA-256 校验、时钟有效期检查与 Denylist 扫描；
    /// 若档案中无活跃包或活跃包已过期/被篡改，则安全回退至 `local + builtin` 基线。
    /// - Parameters:
    ///   - archiveURL: 单一原子持久化档案文件地址。
    ///   - homeDirectory: 用户主目录路径，用于 `HardcodedDenylist` 与规则路径规范化。
    ///   - publicKey: 内置信任的 Ed25519 公钥。
    ///   - builtinPack: 内置基础规则包。
    ///   - localPack: 可选的本地覆盖规则包。
    ///   - fetcher: 可注入的 OTA 拉取实现。
    ///   - clock: 可注入时钟，默认返回当前系统时间。
    public init(
        archiveURL: URL,
        homeDirectory: String,
        publicKey: Curve25519.Signing.PublicKey,
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack? = nil,
        fetcher: any OTAFetching,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        let store = OTASignedArchiveStore(archiveURL: archiveURL)
        let sigVerifier = OTASignatureVerifier(publicKey: publicKey, clock: clock)
        let conflictValidator = OTAConflictValidator(homeDirectory: homeDirectory)

        let baselineEngine = try conflictValidator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        )

        let loadedState = (try? store.load()) ?? OTASignedArchiveState()
        var restoredEngine = baselineEngine
        var restoredPack: DeclarativeRulePack?
        var restoredExpiresAt: Date?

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

        self.archiveStore = store
        self.verifier = sigVerifier
        self.validator = conflictValidator
        self.builtinPack = builtinPack
        self.localPack = localPack
        self.fetcher = fetcher
        self.clock = clock
        self.archiveState = loadedState
        self.currentEngine = restoredEngine
        self.currentOTAPack = restoredPack
        self.activeExpiresAt = restoredExpiresAt
    }

    /// 拉取并应用最新 OTA 规则包。
    ///
    /// 执行流程：并发门禁检查 -> 拉取 -> Ed25519 验签与 SHA-256/有效期校验 ->
    /// 防版本倒退校验（拒绝已安装版本及 `publishedAt <= highestPublishedAt`） ->
    /// Denylist 静态冲突扫描与四层引擎试建 -> 单一档案原子提交 -> 原子切换内存引擎（免重启生效）。
    @discardableResult
    public func applyUpdate() async throws -> DeclarativeRulePack {
        guard !isTransitioning else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 状态正在切换中，拒绝并发更新")
        }
        isTransitioning = true
        defer { isTransitioning = false }

        let payload = try await fetcher.fetchLatest()
        let verified = try verifier.verify(payload: payload)

        // 防版本倒退：拒绝同版重放或旧时间戳降级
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

        let record = OTASignedArchiveRecord(
            packVersion: verified.pack.packVersion,
            manifestData: payload.manifestData,
            rulesData: verified.rulesData,
            signatureData: verified.signatureEd25519,
            publishedAt: verified.manifest.publishedAt,
            expiresAt: verified.manifest.expiresAt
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

        try archiveStore.save(nextState)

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
    public func rollbackToPrevious() throws -> String? {
        guard !isTransitioning else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 状态正在切换中，拒绝并发回滚")
        }
        isTransitioning = true
        defer { isTransitioning = false }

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
            guard let record = archiveState.records[targetVersion],
                  let verified = Self.verifyRecord(
                      record,
                      verifier: verifier,
                      validator: validator,
                      builtinPack: builtinPack,
                      localPack: localPack
                  ) else {
                continue
            }

            var nextState = archiveState
            nextState.activeVersion = targetVersion
            if let idx = nextState.rollbackStack.lastIndex(of: targetVersion) {
                nextState.rollbackStack = Array(nextState.rollbackStack.prefix(idx + 1))
            }
            try archiveStore.save(nextState)

            archiveState = nextState
            currentEngine = verified.engine
            currentOTAPack = verified.bundle.pack
            activeExpiresAt = verified.bundle.manifest.expiresAt
            return targetVersion
        }

        // 无可用历史版本：停用当前 OTA，单一档案原子提交回退至 local + builtin 基线
        let baselineEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        )
        var nextState = archiveState
        nextState.activeVersion = nil
        nextState.rollbackStack = []
        try archiveStore.save(nextState)

        archiveState = nextState
        currentEngine = baselineEngine
        currentOTAPack = nil
        activeExpiresAt = nil
        return nil
    }

    /// 回滚至指定的历史 OTA 版本。必须重新通过完整验签、有效期检查与 Denylist 冲突扫描，否则拒绝回滚。
    public func rollback(to targetVersion: String) throws {
        guard !isTransitioning else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 状态正在切换中，拒绝并发回滚")
        }
        isTransitioning = true
        defer { isTransitioning = false }

        guard let record = archiveState.records[targetVersion] else {
            throw SpaceGuardError.invalidRulePack(reason: "目标回滚版本 \(targetVersion) 不存在于持久化档案")
        }

        let payload = OTAFetchPayload(
            manifestData: record.manifestData,
            rulesData: record.rulesData,
            signatureData: record.signatureData
        )
        let verified = try verifier.verify(payload: payload)
        let candidateEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: verified.pack
        )

        var nextState = archiveState
        nextState.activeVersion = targetVersion
        if let idx = nextState.rollbackStack.lastIndex(of: targetVersion) {
            nextState.rollbackStack = Array(nextState.rollbackStack.prefix(idx + 1))
        } else {
            nextState.rollbackStack.append(targetVersion)
        }
        try archiveStore.save(nextState)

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

    /// 返回当前生效的 OTA 规则包版本号；未启用或已过期失效时返回 `nil`。
    public func activeOTAVersion() -> String? {
        evictExpiredOTACacheIfNeeded()
        return currentOTAPack?.packVersion
    }

    /// 返回当前持久化档案中记录的可回滚 OTA 版本历史栈（按激活顺序排列）。
    public func availableRollbackVersions() -> [String] {
        archiveState.rollbackStack
    }

    // MARK: - 内部过期失效与重验辅助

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

    /// 对档案中保存的完整签名材料执行重验签、有效期检查与 Denylist 冲突扫描。
    private static func verifyRecord(
        _ record: OTASignedArchiveRecord,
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
        guard let verified = try? verifier.verify(payload: payload),
              let engine = try? validator.validateAndBuildEngine(
                  builtinPack: builtinPack,
                  localPack: localPack,
                  otaPack: verified.pack
              ) else {
            return nil
        }
        return (verified, engine)
    }
}
