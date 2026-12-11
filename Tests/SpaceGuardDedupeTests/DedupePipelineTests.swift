import CryptoKit
import Foundation
import Testing
import SpaceGuardCore
import SpaceGuardScanner
@testable import SpaceGuardDedupe

/// 纯内存注入内容读取器（不打开任何真实磁盘文件，支持计数与身份漂移故障注入）。
private final class InMemoryContentReader: DedupeContentReading, @unchecked Sendable {
    private let lock = NSLock()
    private let payloadsByPath: [String: Data]
    private let driftPaths: Set<String>
    private let onPreHashRead: (@Sendable (Int) -> Void)?
    private let onFullHashRead: (@Sendable (Int) -> Void)?
    private(set) var preHashReadPaths: [String] = []
    private(set) var fullHashReadPaths: [String] = []

    init(
        payloadsByPath: [String: Data] = [:],
        driftPaths: Set<String> = [],
        onPreHashRead: (@Sendable (Int) -> Void)? = nil,
        onFullHashRead: (@Sendable (Int) -> Void)? = nil
    ) {
        self.payloadsByPath = payloadsByPath
        self.driftPaths = driftPaths
        self.onPreHashRead = onPreHashRead
        self.onFullHashRead = onFullHashRead
    }

    func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
        let count = lock.withLock { () -> Int in
            preHashReadPaths.append(entry.path)
            return preHashReadPaths.count
        }
        onPreHashRead?(count)
        if driftPaths.contains(entry.path) {
            throw SpaceGuardError.toctouMismatch(path: entry.path, reason: "模拟读取中文件身份发生漂移")
        }
        guard let data = payloadsByPath[entry.path] else {
            throw SpaceGuardError.readFailedForTest(path: entry.path)
        }
        let clamped = max(1, sampleByteCount)
        var hasher = SHA256()
        if data.count <= clamped * 2 {
            hasher.update(data: data)
        } else {
            hasher.update(data: data.prefix(clamped))
            hasher.update(data: data.suffix(clamped))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
        let count = lock.withLock { () -> Int in
            fullHashReadPaths.append(entry.path)
            return fullHashReadPaths.count
        }
        onFullHashRead?(count)
        if driftPaths.contains(entry.path) {
            throw SpaceGuardError.toctouMismatch(path: entry.path, reason: "模拟完整哈希读取中 mtime/size 发生漂移")
        }
        guard let data = payloadsByPath[entry.path] else {
            throw SpaceGuardError.readFailedForTest(path: entry.path)
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

private extension SpaceGuardError {
    static func readFailedForTest(path: String) -> SpaceGuardError {
        .systemCallFailed(operation: "inMemoryRead", path: path, errnoCode: ENOENT)
    }
}

@Suite("SpaceGuardDedupe 四级流水线与保留策略测试")
struct DedupePipelineTests {
    private func makeEntry(
        volumeID: UInt64 = 1,
        fileID: UInt64,
        path: String,
        resolvedPath: String? = nil,
        entryType: FileEntryType = .regularFile,
        logicalBytes: Int64,
        allocatedBytes: Int64? = nil,
        permissionState: PermissionState = .accessible,
        datalessState: DatalessState = .local,
        modifiedAt: Date? = Date(timeIntervalSince1970: 1_700_000_000),
        linkCount: UInt64? = 1,
        cloneStatus: CloneShareStatus = .exclusive
    ) -> DedupeCandidateEntry {
        DedupeCandidateEntry(
            identity: FileIdentity(volumeID: volumeID, fileID: fileID),
            path: path,
            resolvedPath: resolvedPath ?? path,
            entryType: entryType,
            logicalBytes: logicalBytes,
            allocatedBytes: allocatedBytes ?? logicalBytes,
            permissionState: permissionState,
            datalessState: datalessState,
            modifiedAt: modifiedAt,
            linkCount: linkCount,
            cloneStatus: cloneStatus
        )
    }

    @Test("默认 DisabledDedupeContentReader 拒绝打开任何真实文件内容")
    func defaultDisabledReaderRefusesContentAccess() async {
        let pipeline = DedupePipelineActor()
        let entry1 = makeEntry(fileID: 10, path: "/tmp/a.bin", logicalBytes: 4096)
        let entry2 = makeEntry(fileID: 11, path: "/tmp/b.bin", logicalBytes: 4096)

        let report = await pipeline.runPipeline(entries: [entry1, entry2])
        #expect(report.stage1CandidateCount == 2)
        #expect(report.stage2ClusterCount == 1)
        #expect(report.stage3PreHashBucketCount == 0)
        #expect(report.groups.isEmpty)
        #expect(report.skippedEntries.count == 2)
        #expect(report.skippedEntries.allSatisfy { $0.reason == .permissionNotAccessible })
    }

    @Test("硬链接不误报为重复文件，且混合重复组正确扣除硬链接物理占用")
    func hardLinksNotMisreportedAsDuplicates() async throws {
        let payload = Data(repeating: 0xAB, count: 16_384)
        let pathA1 = "/tmp/alpha.bin"
        let pathA2 = "/tmp/alpha_hardlink.bin"
        let pathB = "/tmp/beta.bin"

        let entryA1 = makeEntry(fileID: 100, path: pathA1, logicalBytes: 16_384, linkCount: 2, cloneStatus: .exclusive)
        let entryA2 = makeEntry(fileID: 100, path: pathA2, logicalBytes: 16_384, linkCount: 2, cloneStatus: .exclusive)
        let entryB = makeEntry(fileID: 101, path: pathB, logicalBytes: 16_384, linkCount: 1, cloneStatus: .exclusive)

        let reader = InMemoryContentReader(payloadsByPath: [
            pathA1: payload,
            pathA2: payload,
            pathB: payload
        ])
        let pipeline = DedupePipelineActor(contentReader: reader)

        // 场景 1：仅存在同一物理实体的两个硬链接，绝不误报
        let hardLinkOnlyReport = await pipeline.runPipeline(entries: [entryA1, entryA2])
        #expect(hardLinkOnlyReport.groups.isEmpty)
        #expect(hardLinkOnlyReport.hardLinkOnlyCollapsedCount == 1)
        #expect(reader.preHashReadPaths.isEmpty)

        // 场景 2：新增独立物理实体 B，应产出一个包含 2 个物理实体的重复组，且只按 1 个物理实体估算可释放
        let mixedReport = await pipeline.runPipeline(entries: [entryA1, entryA2, entryB])
        #expect(mixedReport.groups.count == 1)
        let group = try #require(mixedReport.groups.first)
        #expect(group.clusters.count == 2)
        let hardLinkCluster = try #require(group.clusters.first { $0.identity == entryA1.identity })
        #expect(hardLinkCluster.paths.count == 2)
        #expect(group.observedDuplicateAllocatedBytes == 16_384)
        #expect(group.estimatedReclaimableBytes == 16_384)
    }

    @Test("同大小不同内容在预哈希与完整 SHA-256 阶段精确淘汰")
    func sameSizeDifferentContentEliminatedAtPreHashAndFullHash() async throws {
        let size = 20_480
        let baseData = Data((0..<size).map { UInt8($0 % 251) })
        var headDiffData = baseData
        headDiffData[10] ^= 0xFF
        var middleDiffData = baseData
        middleDiffData[size / 2] ^= 0xFF

        let paths = ["/tmp/same_1.dat", "/tmp/same_2.dat", "/tmp/head_diff.dat", "/tmp/mid_diff.dat"]
        let entries = [
            makeEntry(fileID: 201, path: paths[0], logicalBytes: Int64(size)),
            makeEntry(fileID: 202, path: paths[1], logicalBytes: Int64(size)),
            makeEntry(fileID: 203, path: paths[2], logicalBytes: Int64(size)),
            makeEntry(fileID: 204, path: paths[3], logicalBytes: Int64(size))
        ]
        let reader = InMemoryContentReader(payloadsByPath: [
            paths[0]: baseData,
            paths[1]: baseData,
            paths[2]: headDiffData,
            paths[3]: middleDiffData
        ])
        let pipeline = DedupePipelineActor(contentReader: reader, sampleByteCount: 4096)
        let report = await pipeline.runPipeline(entries: entries)

        #expect(report.stage1CandidateCount == 4)
        #expect(report.stage2ClusterCount == 1)
        #expect(report.stage3PreHashBucketCount == 1)
        #expect(report.stage4ConfirmedGroupCount == 1)

        let group = try #require(report.groups.first)
        #expect(group.clusters.count == 2)
        let groupedPaths = Set(group.clusters.flatMap(\.paths))
        #expect(groupedPaths == Set([paths[0], paths[1]]))
    }

    @Test("Dataless、特殊项、权限未知、零身份、缺真实路径与 Denylist 全部被 Stage 1 安全排除且绝不读取内容")
    func unsafeAndSpecialEntriesExcludedWithoutOpeningContent() async {
        let denylist = HardcodedDenylist(homeDirectory: "/Users/testuser")
        let reader = InMemoryContentReader()
        let pipeline = DedupePipelineActor(contentReader: reader, denylist: denylist)

        let candidates: [DedupeCandidateEntry] = [
            makeEntry(fileID: 101, path: "/tmp/dir", entryType: .directory, logicalBytes: 4096),
            makeEntry(fileID: 102, path: "/tmp/link", entryType: .symbolicLink, logicalBytes: 4096),
            makeEntry(fileID: 103, path: "/tmp/empty.txt", logicalBytes: 0),
            makeEntry(fileID: 104, path: "/tmp/icloud.mov", logicalBytes: 4096, datalessState: .dataless),
            makeEntry(fileID: 105, path: "/tmp/unknown_perm.dat", logicalBytes: 4096, permissionState: .unknown),
            makeEntry(fileID: 0, path: "/tmp/zero_ino.dat", logicalBytes: 4096),
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 107),
                path: "/tmp/no_resolved.dat",
                resolvedPath: nil,
                entryType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                permissionState: .accessible,
                datalessState: .local,
                modifiedAt: nil
            ),
            makeEntry(fileID: 108, path: "/Users/testuser/.ssh/id_rsa", logicalBytes: 4096)
        ]

        let report = await pipeline.runPipeline(entries: candidates)
        #expect(report.stage1CandidateCount == 0)
        #expect(report.groups.isEmpty)
        #expect(report.skippedEntries.count == candidates.count)
        #expect(reader.preHashReadPaths.isEmpty)
        #expect(reader.fullHashReadPaths.isEmpty)

        let reasons = Set(report.skippedEntries.map(\.reason))
        #expect(reasons.contains(.nonRegularFile))
        #expect(reasons.contains(.nonPositiveSize))
        #expect(reasons.contains(.notLocalDataless))
        #expect(reasons.contains(.permissionNotAccessible))
        #expect(reasons.contains(.zeroIdentity))
        #expect(reasons.contains(.missingResolvedPath))
        #expect(reasons.contains(.denylistBlocked))
    }

    @Test("读取过程中身份变化立即判定失效剔除，绝不合入重复组")
    func identityDriftDuringReadInvalidatesCandidate() async throws {
        let data = Data(repeating: 0x42, count: 8192)
        let pathA = "/tmp/a.bin"
        let pathB = "/tmp/b.bin"
        let pathC = "/tmp/c_drifted.bin"

        let entries = [
            makeEntry(fileID: 301, path: pathA, logicalBytes: 8192),
            makeEntry(fileID: 302, path: pathB, logicalBytes: 8192),
            makeEntry(fileID: 303, path: pathC, logicalBytes: 8192)
        ]
        let reader = InMemoryContentReader(
            payloadsByPath: [pathA: data, pathB: data, pathC: data],
            driftPaths: [pathC]
        )
        let pipeline = DedupePipelineActor(contentReader: reader)
        let report = await pipeline.runPipeline(entries: entries)

        #expect(report.groups.count == 1)
        let group = try #require(report.groups.first)
        #expect(group.clusters.count == 2)
        #expect(!group.clusters.flatMap(\.paths).contains(pathC))
        #expect(report.skippedEntries.contains { $0.path == pathC && $0.reason == .identityDrift })
    }

    @Test("缺 linkCount 或未知共享 Clone 时已观察分配量有值但可释放量保守置为未知")
    func observedAllocatedSeparatedFromConservativeReclaimable() async throws {
        let payload = Data(repeating: 0x77, count: 8192)
        let path1 = "/tmp/clone_a.bin"
        let path2 = "/tmp/clone_b.bin"
        let path3 = "/tmp/out_of_band_a.bin"
        let path4 = "/tmp/out_of_band_b.bin"

        let reader = InMemoryContentReader(payloadsByPath: [
            path1: payload,
            path2: payload,
            path3: payload,
            path4: payload
        ])
        let pipeline = DedupePipelineActor(contentReader: reader)

        // 场景 A：共享未知（cloneStatus == .unknown）-> observedDuplicateAllocatedBytes > 0，estimatedReclaimableBytes == nil
        let unknownCloneReport = await pipeline.runPipeline(entries: [
            makeEntry(fileID: 401, path: path1, logicalBytes: 8192, linkCount: 1, cloneStatus: .unknown),
            makeEntry(fileID: 402, path: path2, logicalBytes: 8192, linkCount: 1, cloneStatus: .exclusive)
        ])
        let unknownGroup = try #require(unknownCloneReport.groups.first)
        #expect(unknownGroup.observedDuplicateAllocatedBytes == 8192)
        #expect(unknownGroup.estimatedReclaimableBytes == nil)
        #expect(unknownCloneReport.totalObservedDuplicateAllocatedBytes == 8192)
        #expect(unknownCloneReport.totalEstimatedReclaimableBytes == nil)

        // 场景 B：存在未观测到的链外硬链接（linkCount == 2 但仅观测到 1 条路径）-> estimatedReclaimableBytes == nil
        let outOfBandReport = await pipeline.runPipeline(entries: [
            makeEntry(fileID: 403, path: path3, logicalBytes: 8192, linkCount: 2, cloneStatus: .exclusive),
            makeEntry(fileID: 404, path: path4, logicalBytes: 8192, linkCount: 1, cloneStatus: .exclusive)
        ])
        let outOfBandGroup = try #require(outOfBandReport.groups.first)
        #expect(outOfBandGroup.observedDuplicateAllocatedBytes == 8192)
        #expect(outOfBandGroup.estimatedReclaimableBytes == nil)
        #expect(outOfBandReport.totalEstimatedReclaimableBytes == nil)

        // 场景 C：缺少 linkCount（nil）-> estimatedReclaimableBytes == nil
        let nilLinkReport = await pipeline.runPipeline(entries: [
            makeEntry(fileID: 405, path: path1, logicalBytes: 8192, linkCount: nil, cloneStatus: .exclusive),
            makeEntry(fileID: 406, path: path2, logicalBytes: 8192, linkCount: 1, cloneStatus: .exclusive)
        ])
        #expect(nilLinkReport.groups.first?.estimatedReclaimableBytes == nil)
        #expect(nilLinkReport.totalEstimatedReclaimableBytes == nil)
    }

    @Test("保留策略默认不勾选任何待移除项，仅生成建议保留项且手动勾选强制每组至少留一项")
    func retentionPolicyDefaultsToEmptySelectionAndEnforcesMinimumOneRetained() throws {
        let projectID = FileIdentity(volumeID: 1, fileID: 2001)
        let downloadsID = FileIdentity(volumeID: 1, fileID: 2002)
        let desktopID = FileIdentity(volumeID: 1, fileID: 2003)

        let clusterProject = HardLinkCluster(
            identity: projectID,
            paths: ["/tmp/Projects/demo/asset.png"],
            resolvedPaths: ["/tmp/Projects/demo/asset.png"],
            logicalBytes: 10_000,
            allocatedBytes: 12_288,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
            linkCount: 1,
            cloneStatus: .exclusive
        )
        let clusterDownloads = HardLinkCluster(
            identity: downloadsID,
            paths: ["/tmp/Downloads/asset.png"],
            resolvedPaths: ["/tmp/Downloads/asset.png"],
            logicalBytes: 10_000,
            allocatedBytes: 12_288,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_200),
            linkCount: 1,
            cloneStatus: .exclusive
        )
        let clusterDesktop = HardLinkCluster(
            identity: desktopID,
            paths: ["/tmp/Desktop/a.png"],
            resolvedPaths: ["/tmp/Desktop/a.png"],
            logicalBytes: 10_000,
            allocatedBytes: 12_288,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_100),
            linkCount: 1,
            cloneStatus: .exclusive
        )

        let group = DuplicateGroup(
            sha256Hex: String(repeating: "a", count: 64),
            logicalBytes: 10_000,
            clusters: [clusterProject, clusterDownloads, clusterDesktop],
            observedDuplicateAllocatedBytes: 24_576,
            estimatedReclaimableBytes: 24_576
        )

        // 1. 策略应用后：suggestedRetainedClusterID 为 projectID，但 selectedRemovalClusterIDs 必须为空 []
        let decisions = RetentionPolicyEngine.apply(
            strategy: .preferDirectoryPriority(["/tmp/Projects"]),
            to: [group]
        )
        var decision = try #require(decisions[group.id])
        #expect(decision.suggestedRetainedClusterID == projectID)
        #expect(decision.selectedRemovalClusterIDs.isEmpty)

        // 2. 手动勾选前两个待移除项
        decision = RetentionPolicyEngine.toggleRemovalSelection(
            clusterID: downloadsID,
            in: group,
            currentDecision: decision
        )
        decision = RetentionPolicyEngine.toggleRemovalSelection(
            clusterID: desktopID,
            in: group,
            currentDecision: decision
        )
        #expect(decision.selectedRemovalClusterIDs == Set([downloadsID, desktopID]))
        #expect(!RetentionPolicyEngine.canSelectForRemoval(clusterID: projectID, in: group, decision: decision))

        // 3. 尝试勾选最后 1 个未勾选的 projectID 必须被强制拒绝，确保每组至少留 1 项
        let rejected = RetentionPolicyEngine.toggleRemovalSelection(
            clusterID: projectID,
            in: group,
            currentDecision: decision
        )
        #expect(rejected.selectedRemovalClusterIDs == Set([downloadsID, desktopID]))
        #expect(!rejected.selectedRemovalClusterIDs.contains(projectID))

        // 4. 其余保留策略验证
        #expect(RetentionPolicyEngine.selectRetainedCluster(in: group, strategy: .keepNewestModified) == downloadsID)
        #expect(RetentionPolicyEngine.selectRetainedCluster(in: group, strategy: .keepOldestModified) == projectID)
        #expect(RetentionPolicyEngine.selectRetainedCluster(in: group, strategy: .keepShortestPath) == desktopID)
    }

    private func makeThreeDuplicateEntries() -> (entries: [DedupeCandidateEntry], payloads: [String: Data]) {
        let content = Data(repeating: 0x6B, count: 16_384)
        let paths = ["/tmp/dup-cancel-a.bin", "/tmp/dup-cancel-b.bin", "/tmp/dup-cancel-c.bin"]
        let entries = paths.enumerated().map { idx, path in
            makeEntry(fileID: UInt64(5001 + idx), path: path, logicalBytes: 16_384, allocatedBytes: 16_384)
        }
        let payloads = Dictionary(uniqueKeysWithValues: paths.map { ($0, content) })
        return (entries, payloads)
    }

    @Test("预取消任务调用去重流水线与有界批次绝不触发任何内容读取")
    func preCancelledTaskPerformsZeroReadsAndReturnsCancelledState() async {
        let fixture = makeThreeDuplicateEntries()
        let reader = InMemoryContentReader(payloadsByPath: fixture.payloads)
        let pipeline = DedupePipelineActor(contentReader: reader)

        let pipelineTask = Task { () -> DedupePipelineReport in
            withUnsafeCurrentTask { $0?.cancel() }
            return await pipeline.runPipeline(entries: fixture.entries)
        }
        let report = await pipelineTask.value
        #expect(report.groups.isEmpty)
        #expect(report.stage4ConfirmedGroupCount == 0)
        #expect(report.totalObservedDuplicateAllocatedBytes == 0)
        #expect(report.totalEstimatedReclaimableBytes == nil)
        #expect(reader.preHashReadPaths.isEmpty)
        #expect(reader.fullHashReadPaths.isEmpty)

        let batchTask = Task { () -> DedupeBatchOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await pipeline.runBoundedBatch(entries: fixture.entries, coverage: .verifiedCompleteSelection)
        }
        let outcome = await batchTask.value
        #expect(outcome == .cancelled)
        #expect(reader.preHashReadPaths.isEmpty)
        #expect(reader.fullHashReadPaths.isEmpty)
    }

    private final class SyncTaskCancelCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelledCount = 0

        var count: Int {
            lock.withLock { cancelledCount }
        }

        func cancelCurrentTask() {
            let cancelled = withUnsafeCurrentTask { task -> Bool in
                guard let task else { return false }
                task.cancel()
                return true
            }
            if cancelled {
                lock.withLock { cancelledCount += 1 }
            }
        }
    }

    @Test("Stage 3 预哈希中途取消立即中止且不进入 Stage 4 或吐出残缺组")
    func cancellingMidStage3SkipsStage4AndEmitsNoPartialGroups() async {
        let fixture = makeThreeDuplicateEntries()
        let cancelCounter = SyncTaskCancelCounter()
        let reader = InMemoryContentReader(
            payloadsByPath: fixture.payloads,
            onPreHashRead: { count in
                if count == 2 {
                    cancelCounter.cancelCurrentTask()
                }
            }
        )
        let pipeline = DedupePipelineActor(contentReader: reader)
        let report = await Task {
            await pipeline.runPipeline(entries: fixture.entries)
        }.value

        #expect(cancelCounter.count == 1)
        #expect(reader.preHashReadPaths.count == 2)
        #expect(reader.fullHashReadPaths.isEmpty)
        #expect(report.groups.isEmpty)
        #expect(report.stage4ConfirmedGroupCount == 0)
        #expect(report.totalObservedDuplicateAllocatedBytes == 0)
        #expect(report.totalEstimatedReclaimableBytes == nil)
    }

    @Test("Stage 4 全量哈希中途取消绝不吐出残缺重复组且有界批次返回 cancelled")
    func cancellingMidStage4EmitsNoPartialGroupsAndReturnsCancelledBatch() async {
        let fixture = makeThreeDuplicateEntries()

        let pipelineCancelCounter = SyncTaskCancelCounter()
        let pipelineReader = InMemoryContentReader(
            payloadsByPath: fixture.payloads,
            onFullHashRead: { count in
                if count == 2 {
                    pipelineCancelCounter.cancelCurrentTask()
                }
            }
        )
        let directPipeline = DedupePipelineActor(contentReader: pipelineReader)
        let report = await Task {
            await directPipeline.runPipeline(entries: fixture.entries)
        }.value

        #expect(pipelineCancelCounter.count == 1)
        #expect(pipelineReader.preHashReadPaths.count == 3)
        #expect(pipelineReader.fullHashReadPaths.count == 2)
        #expect(report.groups.isEmpty)
        #expect(report.stage4ConfirmedGroupCount == 0)
        #expect(report.totalObservedDuplicateAllocatedBytes == 0)
        #expect(report.totalEstimatedReclaimableBytes == nil)

        let batchCancelCounter = SyncTaskCancelCounter()
        let batchReader = InMemoryContentReader(
            payloadsByPath: fixture.payloads,
            onFullHashRead: { count in
                if count == 2 {
                    batchCancelCounter.cancelCurrentTask()
                }
            }
        )
        let batchPipeline = DedupePipelineActor(contentReader: batchReader)
        let outcome = await Task {
            await batchPipeline.runBoundedBatch(
                entries: fixture.entries,
                coverage: .verifiedCompleteSelection
            )
        }.value

        #expect(batchCancelCounter.count == 1)
        #expect(outcome == .cancelled)
        #expect(batchReader.preHashReadPaths.count == 3)
        #expect(batchReader.fullHashReadPaths.count == 2)
    }
}
