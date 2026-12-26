import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 归属图构建器：聚合独立应用安装副本、生成基础有向归属边并建立三大反向共享索引。
public struct OwnershipGraphBuilder: Sendable {
    private struct CurrentObservation: Sendable {
        let date: Date
        var candidate: InstalledAppRecord?
        var paths: Set<String>
    }

    private var current: [AppInstallationKey: CurrentObservation] = [:]
    private var retainedProtection = OwnershipProtectionEvidence()
    private var extraEdges: [OwnershipGraphEdge] = []
    private var readFailures: [SignalReadFailure] = []
    private var unverifiedRoots: [String] = []
    private var discoveryCoverage: AppDiscoveryCoverage
    private var denylist: HardcodedDenylist

    /// 创建归属图构建器。
    /// - Parameters:
    ///   - discoveryCoverage: 应用发现覆盖度（默认 `.unknown`，必须显式提供完整覆盖证明才允许判独占）。
    ///   - denylist: 硬编码 Denylist 护栏实例。
    public init(
        discoveryCoverage: AppDiscoveryCoverage = .unknown,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) {
        self.discoveryCoverage = discoveryCoverage
        self.denylist = denylist
    }

    /// 设置应用发现覆盖度。
    public mutating func setDiscoveryCoverage(_ coverage: AppDiscoveryCoverage) {
        self.discoveryCoverage = coverage
    }

    /// 记录单条只读信号读取失败（将触发覆盖缺口，禁止判独占）。
    public mutating func addReadFailure(_ failure: SignalReadFailure) {
        readFailures.append(failure)
    }

    /// 批量记录只读信号读取失败。
    public mutating func addReadFailures(_ failures: [SignalReadFailure]) {
        readFailures.append(contentsOf: failures)
    }

    /// 记录未通过已验证根校验或未扫描的目录根（将触发覆盖缺口，禁止判独占）。
    public mutating func addUnverifiedRoot(_ path: String) {
        unverifiedRoots.append(path)
    }

    /// 注册 `AppRecordCollectionResult`，同时保留应用记录、部分读取失败与未验证根。
    public mutating func addCollectionResult(_ result: AppRecordCollectionResult) {
        addApp(result.record)
        readFailures.append(contentsOf: result.readFailures)
        unverifiedRoots.append(contentsOf: result.unverifiedRoots)
    }

    /// 记录 `PackageReceiptBatchResult` 中的部分读取失败。
    public mutating func addReceiptBatchFailures(_ batch: PackageReceiptBatchResult) {
        readFailures.append(contentsOf: batch.readFailures)
    }

    /// 注册一个独立应用安装副本（严格按 `(volumeID, fileID, bundleID)` 区分，绝不合并不同副本）。
    public mutating func addApp(_ record: InstalledAppRecord) {
        let date = record.observedAt
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            addUnverifiedRoot(record.bundlePath)
            return
        }
        // 任何已知共享信号都可用于阻断，但不会并进当前记录或其可持久化边。
        retainedProtection.observe(record)
        let key = record.installationKey
        guard var latest = current[key], date <= latest.date else {
            current[key] = .init(date: date, candidate: record, paths: [record.bundlePath])
            return
        }
        guard date == latest.date else { return }
        latest.paths.insert(record.bundlePath)
        if let candidate = latest.candidate, !Self.hasSameEvidence(candidate, record) {
            latest.candidate = nil
        }
        current[key] = latest
    }

    private static func hasSameEvidence(_ lhs: InstalledAppRecord, _ rhs: InstalledAppRecord) -> Bool {
        lhs.bundlePath.utf8.elementsEqual(rhs.bundlePath.utf8) && lhs.bundleInfo == rhs.bundleInfo
            && lhs.codeSignature == rhs.codeSignature && lhs.containers == rhs.containers
            && lhs.packageReceipts == rhs.packageReceipts
    }

    /// 批量注册独立应用安装副本。
    public mutating func addApps(_ records: [InstalledAppRecord]) {
        for record in records {
            addApp(record)
        }
    }

    /// 补充一条自定义有向归属边（例如由外部观测器或规则关联产生）。
    public mutating func addEdge(_ edge: OwnershipGraphEdge) {
        let normalizedTarget = InstalledAppRecord.normalizeLexicalAbsolutePath(edge.targetPath) ?? edge.targetPath
        let normalizedEdge = OwnershipGraphEdge(
            targetPath: normalizedTarget,
            appInstallationKey: edge.appInstallationKey,
            evidence: edge.evidence,
            confidence: edge.confidence,
            reason: edge.reason,
            firstSeenAt: edge.firstSeenAt,
            lastVerifiedAt: edge.lastVerifiedAt
        )
        extraEdges.append(normalizedEdge)
    }

    /// 构建只读 `OwnershipGraph` 快照。
    public func build() -> OwnershipGraph {
        let appsByKey = current.compactMapValues(\.candidate)
        let conflicting = current.values.filter { $0.candidate == nil }
        let conflictPaths = Set(conflicting.flatMap(\.paths)).sorted()
        let conflictFailures = conflictPaths.map {
            SignalReadFailure(path: $0, kind: .bundleInfo, reason: "同一安装在相同观察时点的归属证据冲突")
        }
        let allFailures = Set(readFailures + conflictFailures).sorted {
            if $0.path != $1.path { return $0.path < $1.path }
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.reason < $1.reason
        }
        let allUnverifiedRoots = Set(unverifiedRoots).sorted()
        var bundleIndex: [String: [InstalledAppRecord]] = [:]
        var appGroupIndex: [String: [InstalledAppRecord]] = [:]
        var teamIndex: [String: [InstalledAppRecord]] = [:]
        var allEdges: [OwnershipGraphEdge] = extraEdges

        let sortedApps = appsByKey.values.sorted { lhs, rhs in
            if lhs.identity.bundleID != rhs.identity.bundleID {
                return lhs.identity.bundleID < rhs.identity.bundleID
            }
            if lhs.identity.installation.volumeID != rhs.identity.installation.volumeID {
                return lhs.identity.installation.volumeID < rhs.identity.installation.volumeID
            }
            return lhs.identity.installation.fileID < rhs.identity.installation.fileID
        }

        for record in sortedApps {
            // 1. 建立三大反向共享索引
            bundleIndex[record.identity.bundleID, default: []].append(record)

            var appGroupsForRecord: Set<String> = Set(record.codeSignature.trustedApplicationGroups)
            for container in record.containers where container.isGroupContainer {
                appGroupsForRecord.insert(container.metadataIdentifier)
            }
            for groupID in appGroupsForRecord.sorted() {
                appGroupIndex[groupID, default: []].append(record)
            }

            if let teamID = record.codeSignature.trustedTeamID, !teamID.isEmpty {
                teamIndex[teamID, default: []].append(record)
            }

            // 2. 生成应用自身强归属边
            allEdges.append(
                OwnershipGraphEdge(
                    targetPath: record.bundlePath,
                    appInstallationKey: record.installationKey,
                    evidence: .ownedBy,
                    confidence: 1.0,
                    reason: "应用捆绑包主目录",
                    firstSeenAt: record.observedAt,
                    lastVerifiedAt: record.observedAt
                )
            )

            // 3. 生成沙盒容器与 Group Container 归属边
            for container in record.containers {
                let normalizedContainerPath = InstalledAppRecord.normalizeLexicalAbsolutePath(container.containerPath)
                    ?? container.containerPath
                let evidence: OwnershipEvidence = container.isGroupContainer ? .sharedBy : .ownedBy
                let reason = container.isGroupContainer
                    ? "沙盒共享容器 \(container.metadataIdentifier)"
                    : "沙盒独占容器 \(container.metadataIdentifier)"
                allEdges.append(
                    OwnershipGraphEdge(
                        targetPath: normalizedContainerPath,
                        appInstallationKey: record.installationKey,
                        evidence: evidence,
                        confidence: 0.95,
                        reason: reason,
                        firstSeenAt: record.observedAt,
                        lastVerifiedAt: record.observedAt
                    )
                )
            }

            // 4. 生成安装包收据线索边（阶段稿仅作归属线索，待绑定目标对象身份后再提升强归属）
            for receipt in record.packageReceipts {
                for ownedPath in receipt.ownedPaths {
                    let normalizedOwnedPath = InstalledAppRecord.normalizeLexicalAbsolutePath(ownedPath) ?? ownedPath
                    allEdges.append(
                        OwnershipGraphEdge(
                            targetPath: normalizedOwnedPath,
                            appInstallationKey: record.installationKey,
                            evidence: .references,
                            confidence: 0.65,
                            reason: "安装包收据线索 \(receipt.packageID)（阶段稿未绑定目标对象身份，不授独占）",
                            firstSeenAt: record.observedAt,
                            lastVerifiedAt: record.observedAt
                        )
                    )
                }
            }
        }

        var edgesByTargetPath: [String: [OwnershipGraphEdge]] = [:]
        for edge in allEdges {
            edgesByTargetPath[edge.targetPath, default: []].append(edge)
        }

        let effectiveCoverage: AppDiscoveryCoverage
        if (!allFailures.isEmpty || !allUnverifiedRoots.isEmpty) && discoveryCoverage == .complete {
            effectiveCoverage = .incomplete
        } else {
            effectiveCoverage = discoveryCoverage
        }

        var graph = OwnershipGraph(
            appsByKey: appsByKey,
            bundleIndex: bundleIndex,
            appGroupIndex: appGroupIndex,
            teamIndex: teamIndex,
            edges: allEdges,
            edgesByTargetPath: edgesByTargetPath,
            discoveryCoverage: effectiveCoverage,
            readFailures: allFailures,
            unverifiedRoots: allUnverifiedRoots,
            denylist: denylist
        )
        graph.conflictedObservationDates = current.compactMapValues { $0.candidate == nil ? $0.date : nil }
        graph.retainedProtection = retainedProtection
        graph.retainedProtection.hasConflictingCurrentObservation = !conflictPaths.isEmpty
        return graph
    }
}
