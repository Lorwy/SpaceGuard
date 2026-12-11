import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDeletion
import SwiftUI

/// 清理页事务预览与分层确认干跑演练的纯内存合成候选条目。
struct TransactionDrillCandidate: Identifiable, Sendable, Equatable {
    let id: UUID
    let identity: FileIdentity
    let displayPath: String
    let canonicalPath: String
    let fileType: FileEntryType
    let logicalBytes: Int64
    let estimatedReclaimableBytes: Int64?
    let riskLevel: RiskLevel
    let ruleID: String?
    let isSelectable: Bool
    var isSelected: Bool

    func title(isEnglish: Bool) -> String {
        switch riskLevel {
        case .r1:
            return isEnglish ? "Synthetic Shader Cache" : "合成着色器缓存"
        case .r2:
            return isEnglish ? "Synthetic Build Log (Unknown Reclaimable)" : "合成构建日志（可释放量未知）"
        case .r3:
            return isEnglish ? "Synthetic Workspace Index (High Impact)" : "合成工作区索引（高影响）"
        case .r4:
            return isEnglish ? "Protected SSH Private Key (Denylist)" : "受保护 SSH 私钥（硬编码保护）"
        case .r0:
            return isEnglish ? "Read-Only Item" : "只读条目"
        }
    }
}

/// 主窗口清理页不可变事务预览、分层风险确认与干跑授权撤销 ViewModel（零磁盘、零废纸篓执行）。
@MainActor
@Observable
final class TransactionPreviewDrillViewModel {
    static let syntheticHomeDirectory = "/Synthetic/Users/preview"
    static let fixedClockDate = Date(timeIntervalSince1970: 1_765_000_000)
    static let defaultAuthorizationTTL: TimeInterval = 300

    private(set) var candidates: [TransactionDrillCandidate]
    private(set) var builtManifest: OperationManifest?
    private(set) var issuedAuthorization: DeletionAuthorization?
    private(set) var isPerformingAuthorityCall: Bool = false
    private(set) var isRevokingPendingToken: Bool = false
    private(set) var statusMessage: String?
    private(set) var lastErrorMessage: String?

    var isR1Confirmed: Bool = false {
        didSet {
            guard !isApplyingProgrammaticReset, oldValue != isR1Confirmed else { return }
            if builtManifest == nil {
                resetConfirmationFlags()
                lastErrorMessage = "尚无已生成清单，确认状态未绑定，已保持未确认。"
                return
            }
            invalidateIssuedAuthorizationOnly(reason: "确认状态已变更，正在撤销旧授权")
        }
    }

    var isR2ExplicitlyConfirmed: Bool = false {
        didSet {
            guard !isApplyingProgrammaticReset, oldValue != isR2ExplicitlyConfirmed else { return }
            if builtManifest == nil {
                resetConfirmationFlags()
                lastErrorMessage = "尚无已生成清单，R2 确认未绑定，已保持未确认。"
                return
            }
            invalidateIssuedAuthorizationOnly(reason: "R2 确认状态已变更，正在撤销旧授权")
        }
    }

    var isR3ExtraConfirmed: Bool = false {
        didSet {
            guard !isApplyingProgrammaticReset, oldValue != isR3ExtraConfirmed else { return }
            if builtManifest == nil {
                resetConfirmationFlags()
                lastErrorMessage = "尚无已生成清单，R3 确认未绑定，已保持未确认。"
                return
            }
            invalidateIssuedAuthorizationOnly(reason: "R3 二次确认状态已变更，正在撤销旧授权")
        }
    }

    var r3ConfirmationReason: String = "" {
        didSet {
            guard !isApplyingProgrammaticReset, oldValue != r3ConfirmationReason else { return }
            if builtManifest == nil {
                resetConfirmationFlags()
                lastErrorMessage = "尚无已生成清单，R3 原因未绑定，已保持清空。"
                return
            }
            invalidateIssuedAuthorizationOnly(reason: "R3 确认原因已编辑，正在撤销旧授权")
        }
    }

    @ObservationIgnored private let denylist: HardcodedDenylist
    @ObservationIgnored private let authority: AuthorizationAuthority
    @ObservationIgnored private let didIssueInMemoryToken: (@MainActor (DeletionAuthorization) async -> Void)?
    @ObservationIgnored private var mutationEpoch: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRevocationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRevokeCount: Int = 0
    @ObservationIgnored private var isApplyingProgrammaticReset: Bool = false

    init(
        authority: AuthorizationAuthority = AuthorizationAuthority(),
        didIssueInMemoryToken: (@MainActor (DeletionAuthorization) async -> Void)? = nil
    ) {
        let denylist = HardcodedDenylist(homeDirectory: Self.syntheticHomeDirectory)
        self.denylist = denylist
        self.authority = authority
        self.didIssueInMemoryToken = didIssueInMemoryToken
        self.candidates = Self.makeInitialCandidates(denylist: denylist)
    }

    var hasPendingAuthorityWork: Bool {
        isPerformingAuthorityCall || isRevokingPendingToken
    }

    var selectedCount: Int {
        candidates.filter { $0.isSelectable && $0.isSelected }.count
    }

    var manifestHighestRisk: RiskLevel? {
        builtManifest?.items.map(\.riskLevel).max()
    }

    var manifestRequiresR2Confirmation: Bool {
        guard let highest = manifestHighestRisk else { return false }
        return highest == .r2 || highest == .r3
    }

    var manifestRequiresR3Confirmation: Bool {
        guard let manifest = builtManifest else { return false }
        return manifest.items.contains { $0.riskLevel == .r3 }
    }

    var manifestR3ItemCount: Int {
        builtManifest?.items.filter { $0.riskLevel == .r3 }.count ?? 0
    }

    /// 切换指定候选的勾选状态；受保护 R4 项绝不可被选中，任何选中变化都会使旧清单、确认与旧授权立即失效并串行撤销。
    func toggleSelection(id: UUID) {
        guard let index = candidates.firstIndex(where: { $0.id == id }) else { return }
        guard candidates[index].isSelectable else {
            lastErrorMessage = "该条目命中 R4 或硬编码 Denylist 红线，禁止选中或进入删除清单。"
            return
        }
        candidates[index].isSelected.toggle()
        invalidateManifestAndResetConfirmations(reason: "候选勾选已变更，请重新构建不可变事务清单")
    }

    /// 调用真实 `ManifestBuilder.build` 生成只读不可变事务清单预览；任何重建都会清空旧确认并串行撤销旧令牌。
    func buildManifestPreview() {
        invalidateManifestAndResetConfirmations(reason: "重建清单已清空旧确认并撤销旧授权")
        lastErrorMessage = nil

        guard selectedCount > 0 else {
            builtManifest = nil
            lastErrorMessage = "请至少勾选一项允许的候选，再生成不可变事务清单。"
            return
        }

        let deletionCandidates = candidates.map { candidate in
            DeletionCandidate(
                id: candidate.id,
                identity: candidate.identity,
                canonicalPath: candidate.canonicalPath,
                resolvedPath: candidate.canonicalPath,
                fileType: candidate.fileType,
                logicalBytes: candidate.logicalBytes,
                estimatedReclaimableBytes: candidate.estimatedReclaimableBytes,
                modifiedAt: Self.fixedClockDate,
                riskLevel: candidate.riskLevel,
                ruleID: candidate.ruleID,
                isSelected: candidate.isSelected,
                isUncertaintyFlagged: false
            )
        }

        do {
            let manifest = try ManifestBuilder.build(
                from: deletionCandidates,
                operationType: .cleanup,
                denylist: denylist,
                createdAt: Self.fixedClockDate
            )
            builtManifest = manifest
            statusMessage = "已通过 ManifestBuilder 生成不可变清单（\(manifest.items.count) 项），请针对当前清单完成分层确认。"
        } catch {
            builtManifest = nil
            lastErrorMessage = "清单构建被拦截：\(error.localizedDescription)"
        }
    }

    /// 按钮入口：异步触发干跑授权签发与校验（主 Actor 上原子防重入，且在途撤销完成前按钮禁用）。
    func triggerIssueDryRun() {
        guard activeTask == nil, !hasPendingAuthorityWork, issuedAuthorization == nil else { return }
        activeTask = Task { @MainActor [weak self] in
            defer { self?.activeTask = nil }
            guard !Task.isCancelled else { return }
            await self?.issueDryRunAuthorization()
        }
    }

    /// 按钮入口：异步触发授权权威撤销（主 Actor 上原子防重入）。
    func triggerRevokeDryRun() {
        guard activeTask == nil, !hasPendingAuthorityWork, issuedAuthorization != nil else { return }
        activeTask = Task { @MainActor [weak self] in
            defer { self?.activeTask = nil }
            guard !Task.isCancelled else { return }
            await self?.revokeDryRunAuthorization()
        }
    }

    /// 调用真实 `AuthorizationAuthority` 签发并逐条核验干跑授权令牌：
    /// 先在主 Actor 上原子占位，再串行等待先前的权威撤销完成，恢复后重新核对全部前提条件。
    func issueDryRunAuthorization() async {
        lastErrorMessage = nil
        guard !isPerformingAuthorityCall else {
            lastErrorMessage = "已有在途授权校验请求，请等待其完成后再试。"
            return
        }
        guard issuedAuthorization == nil else {
            lastErrorMessage = "当前已有生效中的干跑令牌，请先撤销该令牌后再重新签发。"
            return
        }
        guard let initialManifest = builtManifest else {
            lastErrorMessage = "请先勾选允许的候选并生成不可变事务清单。"
            return
        }

        let capturedEpoch = mutationEpoch
        let capturedManifestID = initialManifest.id
        let capturedManifestFingerprint = initialManifest.fingerprint
        isPerformingAuthorityCall = true
        defer { isPerformingAuthorityCall = false }

        // 串行等待所有先前的权威撤销真正完成，彻底保证单有效令牌不变式。
        while let revokeTask = pendingRevocationTask {
            await revokeTask.value
        }

        // 挂起恢复后重新核对代次、取消态、待撤销态、既有令牌及绑定清单是否仍然一致。
        guard capturedEpoch == mutationEpoch,
              !Task.isCancelled,
              !isRevokingPendingToken,
              issuedAuthorization == nil,
              let manifest = builtManifest,
              manifest.id == capturedManifestID,
              manifest.fingerprint == capturedManifestFingerprint else {
            return
        }

        let trimmedReason = r3ConfirmationReason.trimmingCharacters(in: .whitespacesAndNewlines)
        let confirmation = RiskConfirmation(
            manifest: manifest,
            isR1Confirmed: isR1Confirmed,
            isR2ExplicitlyConfirmed: isR2ExplicitlyConfirmed,
            isR3ExtraConfirmed: isR3ExtraConfirmed,
            r3ConfirmationReason: trimmedReason.isEmpty ? nil : trimmedReason,
            r3ConfirmedItemCount: isR3ExtraConfirmed ? manifestR3ItemCount : nil,
            confirmedBy: "preview-user",
            confirmedAt: Self.fixedClockDate
        )

        var candidateToken: DeletionAuthorization?
        do {
            let token = try await authority.issue(
                manifest: manifest,
                confirmation: confirmation,
                now: Self.fixedClockDate,
                ttl: Self.defaultAuthorizationTTL,
                denylist: denylist
            )
            candidateToken = token
            await didIssueInMemoryToken?(token)

            guard capturedEpoch == mutationEpoch, !Task.isCancelled, issuedAuthorization == nil else {
                await revokeOnAuthority(token, reason: "演练状态已变更，统一收尾过时令牌")
                return
            }

            for item in manifest.items {
                try await authority.validate(
                    authorization: token,
                    for: item.id,
                    in: manifest,
                    now: Self.fixedClockDate
                )
            }

            guard capturedEpoch == mutationEpoch, !Task.isCancelled, issuedAuthorization == nil else {
                await revokeOnAuthority(token, reason: "演练状态已变更，统一收尾过时令牌")
                return
            }

            issuedAuthorization = token
            statusMessage = "干跑授权签发并核验通过（Dry-Run Only，未执行任何删除或废纸篓操作）。"
        } catch {
            if let unpublishedToken = candidateToken {
                await revokeOnAuthority(unpublishedToken, reason: "已签发但未成功发布的令牌统一撤销收尾")
            }
            guard capturedEpoch == mutationEpoch else { return }
            issuedAuthorization = nil
            lastErrorMessage = "分层确认或授权验证未通过：\(error.localizedDescription)"
        }
    }

    /// 在真实 `AuthorizationAuthority` 权威容器内串行撤销当前干跑授权令牌（主 Actor 先占位，恢复后复核）。
    func revokeDryRunAuthorization() async {
        guard !isPerformingAuthorityCall else {
            lastErrorMessage = "已有在途授权操作，请等待其完成后再试。"
            return
        }
        guard let token = issuedAuthorization else { return }

        let capturedEpoch = mutationEpoch
        isPerformingAuthorityCall = true
        defer { isPerformingAuthorityCall = false }

        while let revokeTask = pendingRevocationTask {
            await revokeTask.value
        }
        await revokeOnAuthority(token, reason: "用户在干跑演练中撤销授权")
        guard capturedEpoch == mutationEpoch, issuedAuthorization?.id == token.id else { return }
        issuedAuthorization = nil
        lastErrorMessage = nil
        statusMessage = "已在 AuthorizationAuthority 中撤销干跑令牌，旧授权立即失效。"
    }

    /// 重置演练状态至初始零选中、零确认态，并串行撤销任何已签发令牌。
    func resetDrill() {
        // 保留原任务占位，避免取消收尾误清掉新任务。
        activeTask?.cancel()
        mutationEpoch &+= 1
        enqueueSerialRevocation(issuedAuthorization, reason: "重置演练状态")
        issuedAuthorization = nil
        builtManifest = nil
        lastErrorMessage = nil
        statusMessage = "已重置为纯内存干跑初始态（默认全部未选中、未确认）。"
        resetConfirmationFlags()
        for index in candidates.indices {
            candidates[index].isSelected = false
        }
    }

    /// 供测试直接核验共享权威容器内指定令牌的撤销状态。
    func authorityIsRevoked(_ authorizationID: UUID) async -> Bool {
        await authority.isRevoked(authorizationID: authorizationID)
    }

    /// 供测试直接核验共享权威容器对给定令牌、清单与时钟点的放行结果。
    func validateTokenAgainstAuthority(
        _ token: DeletionAuthorization,
        manifest: OperationManifest,
        at now: Date
    ) async -> Bool {
        do {
            for item in manifest.items {
                try await authority.validate(authorization: token, for: item.id, in: manifest, now: now)
            }
            return true
        } catch {
            return false
        }
    }

    private func invalidateManifestAndResetConfirmations(reason: String) {
        activeTask?.cancel()
        mutationEpoch &+= 1
        enqueueSerialRevocation(issuedAuthorization, reason: reason)
        issuedAuthorization = nil
        builtManifest = nil
        lastErrorMessage = nil
        statusMessage = reason
        resetConfirmationFlags()
    }

    private func invalidateIssuedAuthorizationOnly(reason: String) {
        activeTask?.cancel()
        mutationEpoch &+= 1
        if let token = issuedAuthorization {
            enqueueSerialRevocation(token, reason: reason)
            issuedAuthorization = nil
            statusMessage = reason
        }
    }

    private func resetConfirmationFlags() {
        isApplyingProgrammaticReset = true
        isR1Confirmed = false
        isR2ExplicitlyConfirmed = false
        isR3ExtraConfirmed = false
        r3ConfirmationReason = ""
        isApplyingProgrammaticReset = false
    }

    private func revokeOnAuthority(_ token: DeletionAuthorization, reason: String) async {
        await authority.revoke(
            authorizationID: token.id,
            at: Self.fixedClockDate,
            reason: reason
        )
    }

    /// 将权威撤销任务串行排入生产队列，撤销确认完成前 `isRevokingPendingToken` 保持 `true` 并阻塞再签发。
    private func enqueueSerialRevocation(_ token: DeletionAuthorization?, reason: String) {
        guard let token else { return }
        let previousTask = pendingRevocationTask
        let authority = self.authority
        pendingRevokeCount += 1
        isRevokingPendingToken = true

        let revokeTask = Task { @MainActor [weak self] in
            await previousTask?.value
            await authority.revoke(
                authorizationID: token.id,
                at: Self.fixedClockDate,
                reason: reason
            )
            guard let self else { return }
            self.pendingRevokeCount -= 1
            if self.pendingRevokeCount == 0 {
                self.isRevokingPendingToken = false
                self.pendingRevocationTask = nil
            }
        }
        pendingRevocationTask = revokeTask
    }

    private static func makeInitialCandidates(denylist: HardcodedDenylist) -> [TransactionDrillCandidate] {
        let home = syntheticHomeDirectory
        let specs: [(
            uuid: String,
            fileID: UInt64,
            displayPath: String,
            canonicalPath: String,
            type: FileEntryType,
            logical: Int64,
            estimated: Int64?,
            risk: RiskLevel,
            ruleID: String?
        )] = [
            (
                "00000000-0000-0000-0000-000000000301",
                301,
                "~/Library/Caches/com.example.drill/shader.cache",
                "\(home)/Library/Caches/com.example.drill/shader.cache",
                .regularFile,
                134_217_728,
                134_217_728,
                .r1,
                "drill.r1.cache"
            ),
            (
                "00000000-0000-0000-0000-000000000302",
                302,
                "~/Library/Logs/com.example.drill/build.log",
                "\(home)/Library/Logs/com.example.drill/build.log",
                .regularFile,
                52_428_800,
                nil,
                .r2,
                "drill.r2.logs"
            ),
            (
                "00000000-0000-0000-0000-000000000303",
                303,
                "~/Library/Application Support/com.example.drill/workspace-index.db",
                "\(home)/Library/Application Support/com.example.drill/workspace-index.db",
                .regularFile,
                67_108_864,
                67_108_864,
                .r3,
                "drill.r3.workspace"
            ),
            (
                "00000000-0000-0000-0000-000000000304",
                304,
                "~/.ssh/id_ed25519",
                "\(home)/.ssh/id_ed25519",
                .regularFile,
                4_096,
                nil,
                .r4,
                nil
            )
        ]

        return specs.map { spec in
            let blocked = denylist.isBlocked(path: spec.canonicalPath, isDirectory: spec.type == .directory)
            let selectable = spec.risk.isDeletable && !blocked
            return TransactionDrillCandidate(
                id: UUID(uuidString: spec.uuid) ?? UUID(),
                identity: FileIdentity(volumeID: 1, fileID: spec.fileID),
                displayPath: spec.displayPath,
                canonicalPath: spec.canonicalPath,
                fileType: spec.type,
                logicalBytes: spec.logical,
                estimatedReclaimableBytes: spec.estimated,
                riskLevel: spec.risk,
                ruleID: spec.ruleID,
                isSelectable: selectable,
                isSelected: false
            )
        }
    }
}

/// 主窗口清理页不可变事务预览、分层风险确认与干跑授权撤销离线演练视图。
struct TransactionPreviewDrillView: View {
    let isEnglish: Bool
    @Bindable var viewModel: TransactionPreviewDrillViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            dryRunBoundaryBanner
            candidateSelectionCard
            manifestPreviewCard
            tieredConfirmationCard

            if let error = viewModel.lastErrorMessage {
                feedbackBanner(message: error, isError: true)
            } else if let status = viewModel.statusMessage {
                feedbackBanner(message: status, isError: false)
            }

            if let token = viewModel.issuedAuthorization {
                issuedAuthorizationCard(token: token)
            }
        }
        .onDisappear {
            viewModel.resetDrill()
        }
    }

    private var dryRunBoundaryBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield")
                .foregroundStyle(.secondary)
            Text(
                isEnglish
                    ? "Dry-run offline drill only: zero real files touched, zero Trash execution, all items start unselected, and all confirmations default to false."
                    : "纯内存事务干跑演练：绝不触碰本机真实文件、绝不执行废纸篓搬移，所有候选项与分层确认均默认未勾选。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var candidateSelectionCard: some View {
        GroupBox(isEnglish ? "1. Synthetic Candidates (Zero Default Selection)" : "1. 合成候选列表（默认全未勾选）") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(viewModel.candidates) { candidate in
                    HStack(alignment: .center, spacing: 10) {
                        Button {
                            viewModel.toggleSelection(id: candidate.id)
                        } label: {
                            Image(systemName: candidate.isSelected ? "checkmark.square.fill" : "square")
                                .foregroundStyle(candidate.isSelectable ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!candidate.isSelectable)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(candidate.title(isEnglish: isEnglish))
                                    .font(.caption.weight(.semibold))
                                Text(candidate.riskLevel.rawValue)
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(riskBadgeColor(candidate.riskLevel).opacity(0.16), in: Capsule())
                                if !candidate.isSelectable {
                                    Text(isEnglish ? "Denylist Locked" : "Denylist 锁定不可选")
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                            }
                            Text(candidate.displayPath)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Text(reclaimableText(bytes: candidate.estimatedReclaimableBytes))
                            .font(.caption.monospaced())
                            .foregroundStyle(candidate.estimatedReclaimableBytes == nil ? .orange : .secondary)
                    }
                    .padding(.vertical, 2)
                }

                HStack(spacing: 10) {
                    Button(isEnglish ? "Build Immutable Manifest" : "生成不可变事务清单") {
                        viewModel.buildManifestPreview()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.selectedCount == 0)

                    Button(isEnglish ? "Reset Drill" : "重置演练") {
                        viewModel.resetDrill()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .padding(6)
        }
    }

    private var manifestPreviewCard: some View {
        GroupBox(isEnglish ? "2. ManifestBuilder Snapshot" : "2. ManifestBuilder 不可变清单摘要") {
            if let manifest = viewModel.builtManifest {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(isEnglish ? "Manifest ID:" : "清单标识：")
                            .foregroundStyle(.secondary)
                        Text(manifest.id.uuidString)
                            .font(.caption.monospaced())
                    }
                    HStack {
                        Text(isEnglish ? "SHA-256 Fingerprint:" : "内容指纹：")
                            .foregroundStyle(.secondary)
                        Text(String(manifest.fingerprint.prefix(24)) + "…")
                            .font(.caption.monospaced())
                    }
                    HStack {
                        Text(isEnglish ? "Items / Highest Risk:" : "条目数 / 最高风险：")
                            .foregroundStyle(.secondary)
                        Text("\(manifest.items.count) · \(viewModel.manifestHighestRisk?.rawValue ?? "-")")
                            .font(.caption.monospaced())
                        Spacer()
                        Text(isEnglish ? "Conservative Reclaimable:" : "保守预计可释放：")
                            .foregroundStyle(.secondary)
                        Text(reclaimableText(bytes: manifest.estimatedReclaimableBytes))
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(manifest.estimatedReclaimableBytes == nil ? .orange : .primary)
                    }
                }
                .font(.caption)
                .padding(6)
            } else {
                Text(
                    isEnglish
                        ? "No manifest built yet. Select R1/R2/R3 synthetic items above and build an immutable manifest."
                        : "尚未生成清单。请在上方勾选 R1/R2/R3 合成项后点击「生成不可变事务清单」。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(6)
            }
        }
    }

    private var tieredConfirmationCard: some View {
        GroupBox(isEnglish ? "3. Tiered RiskConfirmation & Dry-Run Authority" : "3. 分层风险确认与干跑授权验证") {
            VStack(alignment: .leading, spacing: 8) {
                if viewModel.builtManifest == nil {
                    Text(
                        isEnglish
                            ? "Confirmation is disabled until an immutable manifest is built."
                            : "尚未生成不可变事务清单，当前不可勾选分层确认。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Toggle(
                    isEnglish ? "R1+ Manifest Confirmation (Required)" : "确认执行不可变事务清单（R1+ 必填）",
                    isOn: $viewModel.isR1Confirmed
                )
                .disabled(viewModel.builtManifest == nil)

                if viewModel.manifestRequiresR2Confirmation {
                    Toggle(
                        isEnglish ? "R2 Explicit Confirmation (Non-cache / Unconfirmed)" : "显式确认 R2 风险条目（非纯缓存 / 未知释放量）",
                        isOn: $viewModel.isR2ExplicitlyConfirmed
                    )
                    .disabled(viewModel.builtManifest == nil)
                }

                if viewModel.manifestRequiresR3Confirmation {
                    Toggle(
                        isEnglish
                            ? "R3 Extra High-Impact Confirmation (\(viewModel.manifestR3ItemCount) item)"
                            : "R3 高影响数据额外二次确认（\(viewModel.manifestR3ItemCount) 项）",
                        isOn: $viewModel.isR3ExtraConfirmed
                    )
                    .disabled(viewModel.builtManifest == nil)

                    TextField(
                        isEnglish ? "R3 Confirmation Reason (Required)" : "请输入 R3 二次确认原因（必填）",
                        text: $viewModel.r3ConfirmationReason
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(viewModel.builtManifest == nil)
                }

                HStack(spacing: 10) {
                    Button(isEnglish ? "Verify & Issue Dry-Run Token" : "干跑验证并签发授权令牌") {
                        viewModel.triggerIssueDryRun()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        viewModel.builtManifest == nil
                            || viewModel.issuedAuthorization != nil
                            || viewModel.hasPendingAuthorityWork
                    )

                    Button(isEnglish ? "Revoke Authorization" : "撤销授权令牌") {
                        viewModel.triggerRevokeDryRun()
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.issuedAuthorization == nil || viewModel.hasPendingAuthorityWork)
                }
            }
            .font(.caption)
            .padding(6)
        }
    }

    private func issuedAuthorizationCard(token: DeletionAuthorization) -> some View {
        GroupBox(isEnglish ? "4. Active Dry-Run Token (No Execution)" : "4. 当前已验证干跑令牌（仅授权校验，不执行删除）") {
            VStack(alignment: .leading, spacing: 4) {
                Text("Token ID: \(token.id.uuidString)")
                Text("Fingerprint: \(String(token.manifestFingerprint.prefix(24)))…")
                Text(
                    isEnglish
                        ? "Authorized Items: \(token.authorizedItemIDs.count) · Fixed Drill Clock TTL: \(Int(TransactionPreviewDrillViewModel.defaultAuthorizationTTL))s (not a live countdown)"
                        : "覆盖条目数：\(token.authorizedItemIDs.count) · 固定演练时钟有效期：\(Int(TransactionPreviewDrillViewModel.defaultAuthorizationTTL)) 秒（非真实实时倒计时）"
                )
            }
            .font(.caption.monospaced())
            .padding(6)
        }
    }

    private func feedbackBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "xmark.shield.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .orange : .green)
            Text(message)
                .font(.caption)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((isError ? Color.orange : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private func riskBadgeColor(_ risk: RiskLevel) -> Color {
        switch risk {
        case .r0, .r1: return .green
        case .r2: return .orange
        case .r3, .r4: return .red
        }
    }

    private func reclaimableText(bytes: Int64?) -> String {
        guard let bytes else {
            return isEnglish ? "Unknown (nil)" : "未知 (nil)"
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
