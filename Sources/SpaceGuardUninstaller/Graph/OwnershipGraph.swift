import Foundation
import SpaceGuardCore
import SpaceGuardStorage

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
                reasons: gapReasons
            )
        }

        // 5. 判定是否具备有效强对象绑定归属
        let strongEdges = resolvedEdges.filter { $0.strength == .strong }
        guard let primaryKey = referencingApps.first, !strongEdges.isEmpty else {
            return uncertainAssessment(
                normalizedPath: normalizedPath,
                target: target,
                classification: .weakOrUncertain,
                hasEvidenceGap: false,
                edges: resolvedEdges,
                referencingApps: referencingApps,
                reasons: ["仅命中弱归属信号或缺少对象路径绑定强证据，不当作独占归属"]
            )
        }

        // 6. 签名不可信时（.unsigned / .invalid / .unknown）不当作独占归属
        if let appRecord = appsByKey[primaryKey], appRecord.identity.signatureState != .signed {
            return uncertainAssessment(
                normalizedPath: normalizedPath,
                target: target,
                classification: .weakOrUncertain,
                hasEvidenceGap: false,
                edges: resolvedEdges,
                referencingApps: referencingApps,
                reasons: [
                    "应用签名状态为 \(appRecord.identity.signatureState.rawValue)，无法确认完整代码签名归属，禁止默认选中"
                ]
            )
        }

        // 7. 覆盖完整、无共享冲突、强对象绑定证据且签名有效，才可判定为独占
        return TargetOwnershipAssessment(
            targetPath: normalizedPath,
            isDirectory: target.isDirectory,
            conflictState: .none,
            ownershipClassification: .exclusive,
            isBlockedFromSelection: false,
            defaultSelected: target.baseRisk.allowsDefaultSelection,
            effectiveRisk: target.baseRisk,
            hasEvidenceGap: false,
            denylistMatch: nil,
            edges: resolvedEdges,
            referencingApps: referencingApps,
            reasons: ["覆盖完整且有强对象绑定证据，独占归属应用 \(primaryKey.bundleID)（volume=\(primaryKey.volumeID), inode=\(primaryKey.fileID)）"]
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
        var appRowIDs: [AppInstallationKey: Int64] = [:]
        for (key, record) in appsByKey {
            let rowID = try await ledger.recordAppIdentity(record.identity)
            appRowIDs[key] = rowID
        }

        var storageEdges: [OwnershipEdge] = []
        for edge in edges {
            guard let fileNodeID = fileNodeIDsByPath[edge.targetPath],
                  let appIdentityID = appRowIDs[edge.appInstallationKey] else {
                continue
            }
            storageEdges.append(
                OwnershipEdge(
                    fileNodeID: fileNodeID,
                    appIdentityID: appIdentityID,
                    evidence: edge.evidence,
                    confidence: edge.confidence,
                    firstSeenAt: edge.firstSeenAt,
                    lastVerifiedAt: edge.lastVerifiedAt
                )
            )
        }

        if !storageEdges.isEmpty {
            try await ledger.recordOwnershipEdges(storageEdges)
        }
        return appRowIDs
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
            for container in app.containers where container.isGroupContainer && container.containerPath == normalizedPath {
                groupIDs.insert(container.metadataIdentifier)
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
        reasons: [String]
    ) -> TargetOwnershipAssessment {
        TargetOwnershipAssessment(
            targetPath: normalizedPath,
            isDirectory: target.isDirectory,
            conflictState: .none,
            ownershipClassification: classification,
            isBlockedFromSelection: false,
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
