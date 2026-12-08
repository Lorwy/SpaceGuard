import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 归属图构建器：聚合独立应用安装副本、生成基础有向归属边并建立三大反向共享索引。
public struct OwnershipGraphBuilder: Sendable {
    private var appsByKey: [AppInstallationKey: InstalledAppRecord] = [:]
    private var extraEdges: [OwnershipGraphEdge] = []
    private var discoveryCoverage: AppDiscoveryCoverage
    private var denylist: HardcodedDenylist

    /// 创建归属图构建器。
    /// - Parameters:
    ///   - discoveryCoverage: 应用发现覆盖度（默认 `.complete`）。
    ///   - denylist: 硬编码 Denylist 护栏实例。
    public init(
        discoveryCoverage: AppDiscoveryCoverage = .complete,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) {
        self.discoveryCoverage = discoveryCoverage
        self.denylist = denylist
    }

    /// 设置应用发现覆盖度。
    public mutating func setDiscoveryCoverage(_ coverage: AppDiscoveryCoverage) {
        self.discoveryCoverage = coverage
    }

    /// 注册一个独立应用安装副本（严格按 `(volumeID, fileID, bundleID)` 区分，绝不合并不同副本）。
    public mutating func addApp(_ record: InstalledAppRecord) {
        appsByKey[record.installationKey] = record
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

            var appGroupsForRecord: Set<String> = Set(record.codeSignature.applicationGroups)
            for container in record.containers where container.isGroupContainer {
                appGroupsForRecord.insert(container.metadataIdentifier)
            }
            for groupID in appGroupsForRecord.sorted() {
                appGroupIndex[groupID, default: []].append(record)
            }

            if let teamID = record.identity.teamID, !teamID.isEmpty {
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
                let evidence: OwnershipEvidence = container.isGroupContainer ? .sharedBy : .ownedBy
                let reason = container.isGroupContainer
                    ? "沙盒共享容器 \(container.metadataIdentifier)"
                    : "沙盒独占容器 \(container.metadataIdentifier)"
                allEdges.append(
                    OwnershipGraphEdge(
                        targetPath: container.containerPath,
                        appInstallationKey: record.installationKey,
                        evidence: evidence,
                        confidence: 0.95,
                        reason: reason,
                        firstSeenAt: record.observedAt,
                        lastVerifiedAt: record.observedAt
                    )
                )
            }

            // 4. 生成安装包收据归属边
            for receipt in record.packageReceipts {
                for ownedPath in receipt.ownedPaths {
                    allEdges.append(
                        OwnershipGraphEdge(
                            targetPath: ownedPath,
                            appInstallationKey: record.installationKey,
                            evidence: .installedBy,
                            confidence: 0.90,
                            reason: "安装包收据 \(receipt.packageID)",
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

        return OwnershipGraph(
            appsByKey: appsByKey,
            bundleIndex: bundleIndex,
            appGroupIndex: appGroupIndex,
            teamIndex: teamIndex,
            edges: allEdges,
            edgesByTargetPath: edgesByTargetPath,
            discoveryCoverage: discoveryCoverage,
            denylist: denylist
        )
    }
}
