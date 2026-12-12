import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 仅阻断使用的保守集合。较旧或冲突的观察绝不添加当前记录、归属边或账本资料。
struct OwnershipProtectionEvidence: Sendable {
    private var bundleMembers: [String: Set<AppInstallationKey>] = [:]
    private var groupMembers: [String: Set<AppInstallationKey>] = [:]
    private var teamMembers: [String: Set<AppInstallationKey>] = [:]
    private var groupRoots: [String: Set<String>] = [:]
    private var pathReferences: [String: Set<AppInstallationKey>] = [:]
    var hasConflictingCurrentObservation = false

    mutating func observe(_ record: InstalledAppRecord) {
        let member = record.installationKey
        bundleMembers[member.bundleID, default: []].insert(member)
        if let team = record.codeSignature.trustedTeamID, !team.isEmpty {
            teamMembers[team, default: []].insert(member)
        }
        for group in record.codeSignature.trustedApplicationGroups {
            groupMembers[group, default: []].insert(member)
        }
        addReference(record.bundlePath, member: member)
        for container in record.containers {
            addReference(container.containerPath, member: member)
            if container.isGroupContainer,
               let path = InstalledAppRecord.normalizeLexicalAbsolutePath(container.containerPath) {
                groupMembers[container.metadataIdentifier, default: []].insert(member)
                groupRoots[container.metadataIdentifier, default: []].insert(path)
            }
        }
        for receipt in record.packageReceipts {
            for path in receipt.ownedPaths { addReference(path, member: member) }
        }
    }

    private mutating func addReference(_ path: String, member: AppInstallationKey) {
        if let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(path) {
            pathReferences[normalized, default: []].insert(member)
        }
    }

    func conflict(
        for target: CandidateTargetInput, path: String, currentReferences: [AppInstallationKey]
    ) -> (OwnershipConflictState, String)? {
        var references = pathReferences[path] ?? []
        references.formUnion(currentReferences)
        var bundles = Set(references.map(\.bundleID))
        if let bundle = target.associatedBundleID { bundles.insert(bundle) }
        if bundles.contains(where: { (bundleMembers[$0]?.count ?? 0) > 1 }) {
            return (.duplicateBundleCopy, "不同安装副本仍有历史关联，保守阻断；该关联不代表当前归属。")
        }

        for (group, members) in groupMembers where members.count > 1 {
            if target.associatedAppGroupID == group || (groupRoots[group]?.contains {
                path == $0 || path.hasPrefix($0 + "/")
            } ?? false) {
                return (.sharedAppGroup, "曾观察到应用组共享该目录，保守阻断；该关联不代表当前归属。")
            }
        }
        if let group = target.associatedAppGroupID, let members = groupMembers[group] {
            references.formUnion(members)
        }
        if let team = target.associatedTeamID, let members = teamMembers[team] {
            references.formUnion(members)
        }
        if references.count > 1 {
            return (.sharedComponent, "曾观察到多个独立安装关联该项目，保守阻断；该关联不代表当前归属。")
        }
        return nil
    }
}

/// 多信号有向归属图与反向共享冲突阻断引擎（只读分析，绝不执行删除、关进程或提权操作）。
public struct OwnershipGraph: Sendable {
    /// 已发现的独立应用安装副本（严格以 `AppInstallationKey` 为键，绝不合并同 Bundle ID 第二副本）
    public let appsByKey: [AppInstallationKey: InstalledAppRecord]

    /// 反向索引 1：`bundleID -> [InstalledAppRecord]`（检测同 Bundle ID 第二副本）
    public let bundleIndex: [String: [InstalledAppRecord]]

    /// 反向索引 2：`appGroupID -> [InstalledAppRecord]`（检测共享 App Group 应用）
    public let appGroupIndex: [String: [InstalledAppRecord]]

    /// 反向索引 3：`teamID -> [InstalledAppRecord]`（检测同 Team 共享组件）
    public let teamIndex: [String: [InstalledAppRecord]]

    /// 图内全部有向归属边
    public let edges: [OwnershipGraphEdge]

    /// 按规范化目标路径索引的有向归属边
    public let edgesByTargetPath: [String: [OwnershipGraphEdge]]

    /// 应用发现覆盖度（非 `.complete` 时产生证据缺口并禁止判定独占或默认选中）
    public let discoveryCoverage: AppDiscoveryCoverage

    /// 采集阶段保留的部分只读信号读取失败记录
    public let readFailures: [SignalReadFailure]

    /// 采集阶段保留的未验证或未覆盖路径根
    public let unverifiedRoots: [String]

    /// 硬编码 Denylist 护栏（Layer 0 最高优先级拦截）
    public let denylist: HardcodedDenylist

    /// 同一批次中冲突的身份只写时间与未知状态，不进入当前应用索引或产生归属边。
    var conflictedObservationDates: [AppInstallationKey: Date] = [:]

    /// 由 Builder 注入，仅用于发现需保守阻断的共享线索。
    var retainedProtection = OwnershipProtectionEvidence()

    /// 当前图是否存在覆盖缺口（覆盖状态非 `.complete`、存在读取失败或存在未验证根）。
    public var hasCoverageGap: Bool {
        discoveryCoverage != .complete || !readFailures.isEmpty || !unverifiedRoots.isEmpty
    }

    /// 创建有向归属图实例（建议通过 `OwnershipGraphBuilder` 构建）。
    public init(
        appsByKey: [AppInstallationKey: InstalledAppRecord],
        bundleIndex: [String: [InstalledAppRecord]],
        appGroupIndex: [String: [InstalledAppRecord]],
        teamIndex: [String: [InstalledAppRecord]],
        edges: [OwnershipGraphEdge],
        edgesByTargetPath: [String: [OwnershipGraphEdge]],
        discoveryCoverage: AppDiscoveryCoverage,
        readFailures: [SignalReadFailure] = [],
        unverifiedRoots: [String] = [],
        denylist: HardcodedDenylist
    ) {
        self.appsByKey = appsByKey
        self.bundleIndex = bundleIndex
        self.appGroupIndex = appGroupIndex
        self.teamIndex = teamIndex
        self.edges = edges
        self.edgesByTargetPath = edgesByTargetPath
        self.discoveryCoverage = discoveryCoverage
        self.readFailures = readFailures
        self.unverifiedRoots = unverifiedRoots
        self.denylist = denylist
    }

    /// 对单个候选路径执行只读归属与反向共享冲突评估。
    public func assess(target: CandidateTargetInput, at evaluationDate: Date = Date()) -> TargetOwnershipAssessment {
        let hasEvidenceGap = hasCoverageGap

        // 1. Layer 0：硬编码 Denylist 与非法路径最高优先级阻断（永远 R4）
        if let hit = denylist.match(path: target.path, isDirectory: target.isDirectory) {
            return TargetOwnershipAssessment(
                targetPath: hit.normalizedPath,
                isDirectory: target.isDirectory,
                conflictState: .denylistProtected,
                ownershipClassification: .protected,
                isBlockedFromSelection: true,
                defaultSelected: false,
                effectiveRisk: .r4,
                hasEvidenceGap: hasEvidenceGap,
                denylistMatch: hit,
                edges: [],
                referencingApps: [],
                reasons: ["命中硬编码 Denylist 规则 \(hit.matchedRule)：\(hit.reason)"]
            )
        }
        guard let normalizedPath = denylist.normalizePath(target.path) else {
            return TargetOwnershipAssessment(
                targetPath: target.path,
                isDirectory: target.isDirectory,
                conflictState: .denylistProtected,
                ownershipClassification: .protected,
                isBlockedFromSelection: true,
                defaultSelected: false,
                effectiveRisk: .r4,
                hasEvidenceGap: hasEvidenceGap,
                denylistMatch: nil,
                edges: [],
                referencingApps: [],
                reasons: ["目标路径非法或 Denylist 主目录配置无效，触发 Fail-Closed R4 阻断"]
            )
        }

        // 2. 收集静态图边与基于候选信号的动态归属边
        let resolvedEdges = collectEdges(for: target, normalizedPath: normalizedPath, at: evaluationDate)
        let referencingApps = uniqueSortedApps(from: resolvedEdges)

        // 3. 检查三大反向共享索引冲突
        if let duplicateBundleReason = detectDuplicateBundleCopy(target: target, referencingApps: referencingApps) {
            return blockedAssessment(
                normalizedPath: normalizedPath,
                isDirectory: target.isDirectory,
                conflictState: .duplicateBundleCopy,
                hasEvidenceGap: hasEvidenceGap,
                edges: resolvedEdges,
                referencingApps: referencingApps,
                reasons: [duplicateBundleReason]
            )
        }

        if let sharedGroupReason = detectSharedAppGroup(target: target, normalizedPath: normalizedPath) {
            return blockedAssessment(
                normalizedPath: normalizedPath,
                isDirectory: target.isDirectory,
                conflictState: .sharedAppGroup,
                hasEvidenceGap: hasEvidenceGap,
                edges: resolvedEdges,
                referencingApps: referencingApps,
                reasons: [sharedGroupReason]
            )
        }

        if referencingApps.count >= 2 {
            let bundleList = referencingApps.map(\.bundleID).joined(separator: ", ")
            return blockedAssessment(
                normalizedPath: normalizedPath,
                isDirectory: target.isDirectory,
                conflictState: .sharedComponent,
                hasEvidenceGap: hasEvidenceGap,
                edges: resolvedEdges,
                referencingApps: referencingApps,
                reasons: ["目标被 \(referencingApps.count) 个独立应用共同引用（\(bundleList)），强制阻断勾选"]
            )
        }

        if let (conflict, reason) = retainedProtection.conflict(
            for: target, path: normalizedPath, currentReferences: referencingApps
        ) {
            return blockedAssessment(
                normalizedPath: normalizedPath, isDirectory: target.isDirectory,
                conflictState: conflict, hasEvidenceGap: true, edges: resolvedEdges, referencingApps: referencingApps,
                reasons: [reason]
            )
        }

        // 4. 存在覆盖缺口、读取失败或未验证根时，严禁判为独占归属，必须明确标记不确定
        if hasEvidenceGap {
            var gapReasons = [
                "存在应用发现覆盖缺口（coverage=\(discoveryCoverage.rawValue), 读取失败=\(readFailures.count), 未验证根=\(unverifiedRoots.count)），无法排除第二副本，禁止判定独占或默认选中"
            ]
            if let firstFailure = readFailures.first {
                gapReasons.append("示例读取失败：\(firstFailure.path)（\(firstFailure.reason)）")
            }
            return uncertainAssessment(
                normalizedPath: normalizedPath,
                target: target,
                classification: .uncertainDueToCoverageGap,
                hasEvidenceGap: true,
                edges: resolvedEdges,
                referencingApps: referencingApps,
                reasons: gapReasons,
                blocksSelection: retainedProtection.hasConflictingCurrentObservation
            )
        }

        // 5. 阶段稿保守规则：收据路径、调用方传入边、associatedBundleID、弱信号及不可信签名均只作线索，
        // 绝不授予 .exclusive，defaultSelected 严格保持 false；待后续接入与当前对象身份 (volumeID, fileID) 绑定且覆盖完整的扫描证据后再提升。
        var reasons: [String] = []
        if let primaryKey = referencingApps.first, let appRecord = appsByKey[primaryKey], appRecord.identity.signatureState != .signed {
            reasons.append("应用签名状态为 \(appRecord.identity.signatureState.rawValue)，无法确认完整代码签名归属，禁止默认选中")
        }
        reasons.append("阶段交付仅将收据/外部边/关联信号留作归属线索（待后续接入与当前对象身份 (volumeID, fileID) 绑定且覆盖完整的扫描证据后再提升独占与默认选择）")

        return uncertainAssessment(
            normalizedPath: normalizedPath,
            target: target,
            classification: .weakOrUncertain,
            hasEvidenceGap: false,
            edges: resolvedEdges,
            referencingApps: referencingApps,
            reasons: reasons
        )
    }

    /// 批量评估一组候选目标路径。
    public func assess(targets: [CandidateTargetInput], at evaluationDate: Date = Date()) -> [TargetOwnershipAssessment] {
        targets.map { assess(target: $0, at: evaluationDate) }
    }

    /// 可选将图内应用身份与可映射到 `file_node_id` 的归属边写入 `FeatureLedger`。
    /// - Parameters:
    ///   - ledger: 存储层特征账本 actor。
    ///   - fileNodeIDsByPath: 已知的 `规范化路径 -> FileNode.id` 映射（不匹配的路径跳过写边，防止外键失败）。
    /// - Returns: 每个独立安装副本在账本中的 `AppIdentity.id` 映射。
    @discardableResult
    public func persist(
        to ledger: FeatureLedger,
        fileNodeIDsByPath: [String: Int64]
    ) async throws -> [AppInstallationKey: Int64] {
        var observations = appsByKey.mapValues { record in
            AppIdentityObservation(identity: record.identity, observedAt: record.observedAt)
        }
        for (key, observedAt) in conflictedObservationDates {
            let unknown = AppIdentity(
                installation: FileIdentity(volumeID: key.volumeID, fileID: key.fileID),
                bundleID: key.bundleID, name: key.bundleID, signatureState: .unknown
            )
            observations[key] = AppIdentityObservation(identity: unknown, observedAt: observedAt, isConflicted: true)
        }
        let sorted = observations.sorted { lhs, rhs in
            if lhs.key.bundleID != rhs.key.bundleID { return lhs.key.bundleID < rhs.key.bundleID }
            if lhs.key.volumeID != rhs.key.volumeID { return lhs.key.volumeID < rhs.key.volumeID }
            return lhs.key.fileID < rhs.key.fileID
        }
        guard !sorted.isEmpty else { return [:] }
        let keys = sorted.map(\.key)
        let appIDs = try await ledger.recordOwnershipSnapshot(apps: sorted.map(\.value)) { ids in
            let appRowIDs = Dictionary(uniqueKeysWithValues: zip(keys, ids))
            return edges.compactMap { edge in
                guard appsByKey[edge.appInstallationKey] != nil,
                      let fileNodeID = fileNodeIDsByPath[edge.targetPath],
                      let appIdentityID = appRowIDs[edge.appInstallationKey] else {
                    return nil
                }
                return OwnershipEdge(
                    fileNodeID: fileNodeID,
                    appIdentityID: appIdentityID,
                    evidence: edge.evidence,
                    confidence: edge.confidence,
                    firstSeenAt: edge.firstSeenAt,
                    lastVerifiedAt: edge.lastVerifiedAt
                )
            }
        }
        return Dictionary(uniqueKeysWithValues: zip(keys, appIDs)).filter { appsByKey[$0.key] != nil }
    }

    // MARK: - 内部冲突检测与边收集辅助

    private func collectEdges(
        for target: CandidateTargetInput,
        normalizedPath: String,
        at date: Date
    ) -> [OwnershipGraphEdge] {
        var collected = edgesByTargetPath[normalizedPath] ?? []

        if let bundleID = target.associatedBundleID, let matchedApps = bundleIndex[bundleID] {
            for app in matchedApps {
                collected.append(
                    OwnershipGraphEdge(
                        targetPath: normalizedPath,
                        appInstallationKey: app.installationKey,
                        evidence: .observedWith,
                        confidence: 0.45,
                        reason: "仅作为候选关联线索（Bundle ID \(bundleID)），缺少对象路径绑定强证据",
                        firstSeenAt: date,
                        lastVerifiedAt: date
                    )
                )
            }
        }

        if let groupID = target.associatedAppGroupID, let matchedApps = appGroupIndex[groupID] {
            for app in matchedApps {
                collected.append(
                    OwnershipGraphEdge(
                        targetPath: normalizedPath,
                        appInstallationKey: app.installationKey,
                        evidence: .sharedBy,
                        confidence: 0.92,
                        reason: "候选路径关联 App Group \(groupID)",
                        firstSeenAt: date,
                        lastVerifiedAt: date
                    )
                )
            }
        }

        if let teamID = target.associatedTeamID, let matchedApps = teamIndex[teamID] {
            let evidence: OwnershipEvidence = matchedApps.count >= 2 ? .sharedBy : .references
            let confidence = matchedApps.count >= 2 ? 0.80 : 0.55
            for app in matchedApps {
                collected.append(
                    OwnershipGraphEdge(
                        targetPath: normalizedPath,
                        appInstallationKey: app.installationKey,
                        evidence: evidence,
                        confidence: confidence,
                        reason: "候选路径关联 Team ID \(teamID)（共 \(matchedApps.count) 个应用）",
                        firstSeenAt: date,
                        lastVerifiedAt: date
                    )
                )
            }
        }

        if let hint = target.weakNameMatchHint, !hint.isEmpty {
            let loweredHint = hint.lowercased()
            for app in appsByKey.values {
                let matchesName = app.identity.name.lowercased().contains(loweredHint)
                let matchesBundle = app.identity.bundleID.lowercased().contains(loweredHint)
                if matchesName || matchesBundle {
                    collected.append(
                        OwnershipGraphEdge(
                            targetPath: normalizedPath,
                            appInstallationKey: app.installationKey,
                            evidence: .observedWith,
                            confidence: 0.40,
                            reason: "仅通过名称提示 '\(hint)' 弱关联到 \(app.identity.bundleID)",
                            firstSeenAt: date,
                            lastVerifiedAt: date
                        )
                    )
                }
            }
        }

        return collected
    }

    private func detectDuplicateBundleCopy(
        target: CandidateTargetInput,
        referencingApps: [AppInstallationKey]
    ) -> String? {
        var candidateBundleIDs: Set<String> = Set(referencingApps.map(\.bundleID))
        if let explicitBundleID = target.associatedBundleID {
            candidateBundleIDs.insert(explicitBundleID)
        }
        for bundleID in candidateBundleIDs.sorted() {
            if let copies = bundleIndex[bundleID], copies.count >= 2 {
                return "检测到 Bundle ID '\(bundleID)' 存在 \(copies.count) 个独立安装副本，关联服务目录强制阻断清理"
            }
        }
        return nil
    }

    private func detectSharedAppGroup(
        target: CandidateTargetInput,
        normalizedPath: String
    ) -> String? {
        var groupIDs: Set<String> = []
        if let explicitGroupID = target.associatedAppGroupID {
            groupIDs.insert(explicitGroupID)
        }
        for app in appsByKey.values {
            for container in app.containers where container.isGroupContainer {
                let normalizedContainer = InstalledAppRecord.normalizeLexicalAbsolutePath(container.containerPath)
                    ?? container.containerPath
                if normalizedContainer == normalizedPath || normalizedPath.hasPrefix(normalizedContainer + "/") {
                    groupIDs.insert(container.metadataIdentifier)
                }
            }
        }
        for groupID in groupIDs.sorted() {
            if let apps = appGroupIndex[groupID], apps.count >= 2 {
                let bundles = apps.map(\.identity.bundleID).joined(separator: ", ")
                return "App Group '\(groupID)' 被 \(apps.count) 个独立应用共享（\(bundles)），强制阻断清理"
            }
        }
        return nil
    }

    private func uniqueSortedApps(from edges: [OwnershipGraphEdge]) -> [AppInstallationKey] {
        var seen: Set<AppInstallationKey> = []
        var unique: [AppInstallationKey] = []
        for edge in edges {
            if seen.insert(edge.appInstallationKey).inserted {
                unique.append(edge.appInstallationKey)
            }
        }
        return unique.sorted { lhs, rhs in
            if lhs.bundleID != rhs.bundleID { return lhs.bundleID < rhs.bundleID }
            if lhs.volumeID != rhs.volumeID { return lhs.volumeID < rhs.volumeID }
            return lhs.fileID < rhs.fileID
        }
    }

    private func uncertainAssessment(
        normalizedPath: String,
        target: CandidateTargetInput,
        classification: OwnershipClassification,
        hasEvidenceGap: Bool,
        edges: [OwnershipGraphEdge],
        referencingApps: [AppInstallationKey],
        reasons: [String],
        blocksSelection: Bool = false
    ) -> TargetOwnershipAssessment {
        TargetOwnershipAssessment(
            targetPath: normalizedPath,
            isDirectory: target.isDirectory,
            conflictState: .none,
            ownershipClassification: classification,
            isBlockedFromSelection: blocksSelection,
            defaultSelected: false,
            effectiveRisk: target.baseRisk.elevated(to: .r2),
            hasEvidenceGap: hasEvidenceGap,
            denylistMatch: nil,
            edges: edges,
            referencingApps: referencingApps,
            reasons: reasons
        )
    }

    private func blockedAssessment(
        normalizedPath: String,
        isDirectory: Bool,
        conflictState: OwnershipConflictState,
        hasEvidenceGap: Bool,
        edges: [OwnershipGraphEdge],
        referencingApps: [AppInstallationKey],
        reasons: [String]
    ) -> TargetOwnershipAssessment {
        TargetOwnershipAssessment(
            targetPath: normalizedPath,
            isDirectory: isDirectory,
            conflictState: conflictState,
            ownershipClassification: .shared,
            isBlockedFromSelection: true,
            defaultSelected: false,
            effectiveRisk: .r4,
            hasEvidenceGap: hasEvidenceGap,
            denylistMatch: nil,
            edges: edges,
            referencingApps: referencingApps,
            reasons: reasons
        )
    }
}
