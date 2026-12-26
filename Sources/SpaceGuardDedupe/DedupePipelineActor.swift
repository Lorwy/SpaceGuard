import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 四级精确重复文件识别流水线 Actor（纯只读注入式分析，默认停用本地磁盘读取，严禁任何文件删除或云占位实体化）。
public actor DedupePipelineActor {
    /// 文件内容读取器（默认使用 `DisabledDedupeContentReader`，需显式注入已授权读取器或测试替身）
    private let contentReader: any DedupeContentReading

    /// 硬编码 Denylist 安全护栏
    private let denylist: HardcodedDenylist

    /// Stage 3 首尾采样预哈希单侧采样字节数（默认 4 KiB）
    private let sampleByteCount: Int

    /// Stage 4 完整流式 SHA-256 分块大小（默认 64 KiB）
    private let streamChunkSize: Int

    /// 创建精确重复流水线 Actor。
    /// - Parameters:
    ///   - contentReader: 内容读取器，默认使用 `DisabledDedupeContentReader()`（未注入已授权读取器前拒绝打开真实文件）。
    ///   - denylist: 硬编码 Denylist 实例，默认使用当前用户主目录初始化。
    ///   - sampleByteCount: 首尾采样字节数，默认 `4096`。
    ///   - streamChunkSize: 完整流式哈希分块大小，默认 `65536`。
    public init(
        contentReader: any DedupeContentReading = DisabledDedupeContentReader(),
        denylist: HardcodedDenylist = HardcodedDenylist(),
        sampleByteCount: Int = 4096,
        streamChunkSize: Int = 65_536
    ) {
        self.contentReader = contentReader
        self.denylist = denylist
        self.sampleByteCount = max(1, sampleByteCount)
        self.streamChunkSize = max(1024, streamChunkSize)
    }

    /// 在已声明的上游范围内执行最多一个有界批次。此入口不负责获得内容授权。
    package func runBoundedBatch(
        entries: [DedupeCandidateEntry],
        coverage: DedupeBatchInputCoverage,
        budget: DedupeBatchBudget = DedupeBatchBudget()
    ) async -> DedupeBatchOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard entries.count <= budget.candidateLimit else { return .budgetExceeded(.candidateCount) }
        guard !(contentReader is DisabledDedupeContentReader) else { return .contentReaderUnavailable }

        var eligible: [DedupeCandidateEntry] = []
        var gaps: Set<DedupeBatchCoverageGap> = coverage == .verifiedCompleteSelection
            ? [] : [.upstreamIncompleteOrUnverified]
        var logicalBytes: Int64 = 0
        var allocatedBytes: Int64 = 0
        var identities: [FileIdentity: (logicalBytes: Int64, modifiedAt: Date)] = [:]
        var paths: [String: FileIdentity] = [:]
        for entry in entries {
            if Task.isCancelled { return .cancelled }
            // 零字节与已知非普通文件不在现有精确重复识别范围；未知类型不是已确认排除。
            if entry.entryType == .unknown {
                gaps.insert(.invalidCandidateFacts)
                continue
            }
            guard entry.entryType == .regularFile else { continue }
            guard entry.logicalBytes >= 0, entry.allocatedBytes >= 0 else {
                gaps.insert(.invalidCandidateFacts)
                continue
            }
            guard entry.logicalBytes > 0 else { continue }
            guard stage1SkipReason(for: entry) == nil,
                  let modified = entry.modifiedAt, modified.timeIntervalSince1970.isFinite else {
                gaps.insert(.candidatesNotVerified)
                continue
            }
            // 同一身份的矛盾事实或同一路径的不同身份不能进入不同大小桶或参与汇总。
            if let prior = identities[entry.identity], prior.logicalBytes != entry.logicalBytes || prior.modifiedAt != modified {
                return .partial(confirmedGroups: [], reasons: gaps.union([.invalidCandidateFacts]))
            }
            if let prior = paths[entry.path], prior != entry.identity {
                return .partial(confirmedGroups: [], reasons: gaps.union([.invalidCandidateFacts]))
            }
            identities[entry.identity] = (entry.logicalBytes, modified)
            paths[entry.path] = entry.identity
            // 对遵循约定的 reader，两遍读取至多为已通过候选逻辑字节累计的两倍。
            guard entry.logicalBytes <= budget.logicalByteLimit - logicalBytes else {
                return .budgetExceeded(.logicalBytes)
            }
            logicalBytes += entry.logicalBytes
            // 旧报告内部对各组分配字节求和；预先保证即使处理全批也不能溢出。
            let (nextAllocated, overflow) = allocatedBytes.addingReportingOverflow(entry.allocatedBytes)
            guard !overflow else { return .partial(confirmedGroups: [], reasons: gaps.union([.invalidCandidateFacts])) }
            allocatedBytes = nextAllocated
            eligible.append(entry)
        }

        let report = await runPipeline(entries: eligible)
        guard !Task.isCancelled else { return .cancelled }
        if !report.skippedEntries.isEmpty { gaps.insert(.candidatesNotVerified) }
        if gaps.isEmpty { return .complete(report) }
        return .partial(confirmedGroups: report.groups.map {
            DuplicateGroup(
                sha256Hex: $0.sha256Hex, logicalBytes: $0.logicalBytes, clusters: $0.clusters,
                observedDuplicateAllocatedBytes: $0.observedDuplicateAllocatedBytes, estimatedReclaimableBytes: nil
            )
        }, reasons: gaps)
    }

    /// 执行四级精确重复文件识别流水线。
    /// - Parameter entries: 待分析的候选条目列表。
    /// - Returns: 只读流水线分析报告（含确认重复组、各阶段计数与跳过审计记录）。
    public func runPipeline(entries: [DedupeCandidateEntry]) async -> DedupePipelineReport {
        if Task.isCancelled {
            return Self.makeCancelledReport(skippedEntries: [])
        }

        var skippedEntries: [DedupeSkippedEntry] = []

        // Stage 1: 安全与特殊项过滤（绝不打开未本地驻留、权限未知、零身份、未确认路径或 Denylist 项）
        let stage1Passed = filterStage1(entries: entries, skippedEntries: &skippedEntries)

        // Stage 2: Size 分桶与 (volumeID, fileID) 硬链接消重
        let stage2Result = clusterStage2(entries: stage1Passed)
        if Task.isCancelled {
            return Self.makeCancelledReport(
                skippedEntries: skippedEntries,
                stage1CandidateCount: stage1Passed.count,
                stage2BucketCount: stage2Result.rawSizeBucketCount,
                stage2ClusterCount: stage2Result.multiClusterBuckets.count,
                hardLinkOnlyCollapsedCount: stage2Result.hardLinkOnlyCollapsedCount
            )
        }

        // Stage 3: 首尾采样预哈希（带读取前后身份防漂移复核）
        let stage3Buckets = await filterStage3PreHash(
            buckets: stage2Result.multiClusterBuckets,
            skippedEntries: &skippedEntries
        )
        if Task.isCancelled {
            return Self.makeCancelledReport(
                skippedEntries: skippedEntries,
                stage1CandidateCount: stage1Passed.count,
                stage2BucketCount: stage2Result.rawSizeBucketCount,
                stage2ClusterCount: stage2Result.multiClusterBuckets.count,
                hardLinkOnlyCollapsedCount: stage2Result.hardLinkOnlyCollapsedCount
            )
        }

        // Stage 4: 完整流式 SHA-256（带读取前后身份防漂移复核）
        let finalGroups = await confirmStage4FullHash(
            buckets: stage3Buckets,
            skippedEntries: &skippedEntries
        )
        if Task.isCancelled {
            return Self.makeCancelledReport(
                skippedEntries: skippedEntries,
                stage1CandidateCount: stage1Passed.count,
                stage2BucketCount: stage2Result.rawSizeBucketCount,
                stage2ClusterCount: stage2Result.multiClusterBuckets.count,
                stage3PreHashBucketCount: stage3Buckets.count,
                hardLinkOnlyCollapsedCount: stage2Result.hardLinkOnlyCollapsedCount
            )
        }

        let sortedGroups = finalGroups.sorted { lhs, rhs in
            if lhs.observedDuplicateAllocatedBytes != rhs.observedDuplicateAllocatedBytes {
                return lhs.observedDuplicateAllocatedBytes > rhs.observedDuplicateAllocatedBytes
            }
            return lhs.sha256Hex < rhs.sha256Hex
        }

        let totalObserved = sortedGroups.reduce(Int64(0)) { $0 + $1.observedDuplicateAllocatedBytes }
        let totalReclaimable: Int64?
        if sortedGroups.isEmpty {
            totalReclaimable = 0
        } else if sortedGroups.allSatisfy({ $0.estimatedReclaimableBytes != nil }) {
            totalReclaimable = sortedGroups.reduce(Int64(0)) { $0 + ($1.estimatedReclaimableBytes ?? 0) }
        } else {
            // 存在共享未知或可能链外硬链接的组，保守将总可释放量置为 nil（未知）
            totalReclaimable = nil
        }

        return DedupePipelineReport(
            groups: sortedGroups,
            skippedEntries: skippedEntries,
            stage1CandidateCount: stage1Passed.count,
            stage2BucketCount: stage2Result.rawSizeBucketCount,
            stage2ClusterCount: stage2Result.multiClusterBuckets.count,
            stage3PreHashBucketCount: stage3Buckets.count,
            stage4ConfirmedGroupCount: sortedGroups.count,
            hardLinkOnlyCollapsedCount: stage2Result.hardLinkOnlyCollapsedCount,
            totalObservedDuplicateAllocatedBytes: totalObserved,
            totalEstimatedReclaimableBytes: totalReclaimable
        )
    }

    /// 便捷入口：从 `#3` `ScanResult` 转换候选条目并执行流水线。
    /// - Parameters:
    ///   - scanResult: `#3` 扫描输出结果。
    ///   - resolvePath: 路径真实性解析闭包（由外部提供已验证的真实路径；返回 `nil` 时将在 Stage 1 安全跳过）。
    /// - Returns: 只读流水线分析报告。
    public func runPipeline(
        scanResult: ScanResult,
        resolvePath: @Sendable (ScannedEntry) -> String?
    ) async -> DedupePipelineReport {
        let candidates = scanResult.entries.map { entry in
            DedupeCandidateEntry(scannedEntry: entry, resolvedPath: resolvePath(entry))
        }
        return await runPipeline(entries: candidates)
    }

    // MARK: - Stage 1: 安全与特殊项过滤

    private func filterStage1(
        entries: [DedupeCandidateEntry],
        skippedEntries: inout [DedupeSkippedEntry]
    ) -> [DedupeCandidateEntry] {
        var passed: [DedupeCandidateEntry] = []
        passed.reserveCapacity(entries.count)

        for entry in entries {
            if let skipReason = stage1SkipReason(for: entry) {
                skippedEntries.append(
                    DedupeSkippedEntry(path: entry.path, reason: skipReason)
                )
                continue
            }
            passed.append(entry)
        }
        return passed
    }

    private func stage1SkipReason(for entry: DedupeCandidateEntry) -> DedupeSkipReason? {
        guard entry.entryType == .regularFile else {
            return .nonRegularFile
        }
        guard entry.logicalBytes > 0 else {
            return .nonPositiveSize
        }
        guard entry.datalessState == .local else {
            return .notLocalDataless
        }
        guard entry.permissionState == .accessible else {
            return .permissionNotAccessible
        }
        guard entry.identity.volumeID != 0 && entry.identity.fileID != 0 else {
            return .zeroIdentity
        }
        guard let resolvedPath = entry.resolvedPath, !resolvedPath.isEmpty else {
            return .missingResolvedPath
        }
        if denylist.isBlocked(path: entry.path, resolvedPath: resolvedPath, isDirectory: false) {
            return .denylistBlocked
        }
        return nil
    }

    // MARK: - Stage 2: Size 分桶与硬链接消重

    private struct ClusteredCandidate: Sendable {
        let cluster: HardLinkCluster
        let representative: DedupeCandidateEntry
    }

    private struct Stage2Output: Sendable {
        let rawSizeBucketCount: Int
        let hardLinkOnlyCollapsedCount: Int
        let multiClusterBuckets: [[ClusteredCandidate]]
    }

    private func clusterStage2(entries: [DedupeCandidateEntry]) -> Stage2Output {
        let bySize = Dictionary(grouping: entries, by: \.logicalBytes)
        var rawSizeBucketCount = 0
        var hardLinkOnlyCollapsedCount = 0
        var multiClusterBuckets: [[ClusteredCandidate]] = []

        for (_, bucketEntries) in bySize where bucketEntries.count >= 2 {
            rawSizeBucketCount += 1

            // 按 (volumeID, fileID) 将同一物理实体的多条硬链接路径折叠为单个簇
            let byIdentity = Dictionary(grouping: bucketEntries, by: \.identity)
            var clusters: [ClusteredCandidate] = []
            clusters.reserveCapacity(byIdentity.count)

            for (identity, groupEntries) in byIdentity {
                let sortedGroup = groupEntries.sorted { $0.path < $1.path }
                guard let representative = sortedGroup.first else {
                    continue
                }

                var seenPaths: Set<String> = []
                var uniquePaths: [String] = []
                var uniqueResolved: [String] = []
                for item in sortedGroup {
                    if seenPaths.insert(item.path).inserted {
                        uniquePaths.append(item.path)
                        if let resolved = item.resolvedPath {
                            uniqueResolved.append(resolved)
                        }
                    }
                }

                let maxAllocated = sortedGroup.map(\.allocatedBytes).max() ?? representative.allocatedBytes
                let observedLinkCount = sortedGroup.compactMap(\.linkCount).max()
                let aggregatedCloneStatus = aggregateCloneStatus(sortedGroup.map(\.cloneStatus))

                let cluster = HardLinkCluster(
                    identity: identity,
                    paths: uniquePaths,
                    resolvedPaths: uniqueResolved,
                    logicalBytes: representative.logicalBytes,
                    allocatedBytes: max(0, maxAllocated),
                    modifiedAt: representative.modifiedAt,
                    linkCount: observedLinkCount,
                    cloneStatus: aggregatedCloneStatus
                )
                clusters.append(ClusteredCandidate(cluster: cluster, representative: representative))
            }

            if clusters.count < 2 {
                // 该 Size 桶内全部路径都指向同一个 (volumeID, fileID)，属于硬链接而非重复文件
                hardLinkOnlyCollapsedCount += 1
                continue
            }

            clusters.sort { $0.cluster.primaryPath < $1.cluster.primaryPath }
            multiClusterBuckets.append(clusters)
        }

        return Stage2Output(
            rawSizeBucketCount: rawSizeBucketCount,
            hardLinkOnlyCollapsedCount: hardLinkOnlyCollapsedCount,
            multiClusterBuckets: multiClusterBuckets
        )
    }

    private func aggregateCloneStatus(_ statuses: [CloneShareStatus]) -> CloneShareStatus {
        if statuses.contains(.sharedClone) {
            return .sharedClone
        }
        if !statuses.isEmpty && statuses.allSatisfy({ $0 == .exclusive }) {
            return .exclusive
        }
        return .unknown
    }

    private static func makeCancelledReport(
        skippedEntries: [DedupeSkippedEntry],
        stage1CandidateCount: Int = 0,
        stage2BucketCount: Int = 0,
        stage2ClusterCount: Int = 0,
        stage3PreHashBucketCount: Int = 0,
        hardLinkOnlyCollapsedCount: Int = 0
    ) -> DedupePipelineReport {
        // 取消时绝不吐出残缺重复组，且因覆盖不完整保守将可释放量置为 nil（未知）。
        DedupePipelineReport(
            groups: [],
            skippedEntries: skippedEntries,
            stage1CandidateCount: stage1CandidateCount,
            stage2BucketCount: stage2BucketCount,
            stage2ClusterCount: stage2ClusterCount,
            stage3PreHashBucketCount: stage3PreHashBucketCount,
            stage4ConfirmedGroupCount: 0,
            hardLinkOnlyCollapsedCount: hardLinkOnlyCollapsedCount,
            totalObservedDuplicateAllocatedBytes: 0,
            totalEstimatedReclaimableBytes: nil
        )
    }

    // MARK: - Stage 3: 首尾采样预哈希

    private func filterStage3PreHash(
        buckets: [[ClusteredCandidate]],
        skippedEntries: inout [DedupeSkippedEntry]
    ) async -> [[ClusteredCandidate]] {
        var nextBuckets: [[ClusteredCandidate]] = []

        for bucket in buckets {
            if Task.isCancelled {
                return []
            }
            var byPreHash: [String: [ClusteredCandidate]] = [:]

            for item in bucket {
                if Task.isCancelled { return [] }
                do {
                    let preHash = try contentReader.readPreHash(
                        entry: item.representative,
                        sampleByteCount: sampleByteCount
                    )
                    if Task.isCancelled { return [] }
                    byPreHash[preHash, default: []].append(item)
                } catch {
                    skippedEntries.append(makeReadSkipRecord(path: item.representative.path, error: error))
                }
            }

            for (_, matched) in byPreHash where matched.count >= 2 {
                nextBuckets.append(matched)
            }
            await Task.yield()
        }

        return Task.isCancelled ? [] : nextBuckets
    }

    // MARK: - Stage 4: 完整流式 SHA-256

    private func confirmStage4FullHash(
        buckets: [[ClusteredCandidate]],
        skippedEntries: inout [DedupeSkippedEntry]
    ) async -> [DuplicateGroup] {
        var confirmedGroups: [DuplicateGroup] = []

        for bucket in buckets {
            if Task.isCancelled {
                return []
            }
            var byFullHash: [String: [HardLinkCluster]] = [:]

            for item in bucket {
                if Task.isCancelled { return [] }
                do {
                    let fullHash = try contentReader.readFullSHA256(
                        entry: item.representative,
                        chunkSize: streamChunkSize
                    )
                    if Task.isCancelled { return [] }
                    byFullHash[fullHash, default: []].append(item.cluster)
                } catch {
                    skippedEntries.append(makeReadSkipRecord(path: item.representative.path, error: error))
                }
            }

            for (sha256Hex, clusters) in byFullHash where clusters.count >= 2 {
                let sortedClusters = clusters.sorted { $0.primaryPath < $1.primaryPath }
                let logicalBytes = sortedClusters.first?.logicalBytes ?? 0

                // 已观察到的重复副本分配量：扣除至少保留 1 份主副本的物理占用
                let totalAllocated = sortedClusters.reduce(Int64(0)) { $0 + $1.allocatedBytes }
                let maxAllocated = sortedClusters.map(\.allocatedBytes).max() ?? 0
                let observedDuplicateAllocated = max(0, totalAllocated - maxAllocated)

                // 保守可释放量：只有当组内全部实体均确认独占（.exclusive）且无链外硬链接时才给出，否则置为 nil（未知）
                let estimatedReclaimable: Int64? = sortedClusters.allSatisfy(\.isReclaimableKnown)
                    ? observedDuplicateAllocated
                    : nil

                confirmedGroups.append(
                    DuplicateGroup(
                        sha256Hex: sha256Hex,
                        logicalBytes: logicalBytes,
                        clusters: sortedClusters,
                        observedDuplicateAllocatedBytes: observedDuplicateAllocated,
                        estimatedReclaimableBytes: estimatedReclaimable
                    )
                )
            }
            await Task.yield()
        }

        return Task.isCancelled ? [] : confirmedGroups
    }

    private func makeReadSkipRecord(path: String, error: Error) -> DedupeSkippedEntry {
        if let sgError = error as? SpaceGuardError {
            switch sgError {
            case .toctouMismatch(_, let reason):
                return DedupeSkippedEntry(path: path, reason: .identityDrift, detail: reason)
            case .permissionDenied(_, let code):
                return DedupeSkippedEntry(path: path, reason: .permissionNotAccessible, detail: "errno=\(code)")
            default:
                return DedupeSkippedEntry(path: path, reason: .readFailed, detail: sgError.localizedDescription)
            }
        }
        return DedupeSkippedEntry(path: path, reason: .readFailed, detail: error.localizedDescription)
    }
}
