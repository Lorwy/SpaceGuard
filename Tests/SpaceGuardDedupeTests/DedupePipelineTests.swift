import Darwin
import Foundation
import Testing
import SpaceGuardCore
import SpaceGuardScanner
@testable import SpaceGuardDedupe

/// 计数与可编程故障注入测试读取器（用于验证 Stage 1 零读取与读取中身份漂移失效）。
private final class SpyContentReader: DedupeContentReading, @unchecked Sendable {
    private let lock = NSLock()
    private let underlying = LocalDedupeContentReader()
    private(set) var preHashReadPaths: [String] = []
    private(set) var fullHashReadPaths: [String] = []
    private let driftPaths: Set<String>

    init(driftPaths: Set<String> = []) {
        self.driftPaths = driftPaths
    }

    func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
        lock.withLock {
            preHashReadPaths.append(entry.path)
        }
        if driftPaths.contains(entry.path) {
            throw SpaceGuardError.toctouMismatch(path: entry.path, reason: "模拟读取中文件身份发生漂移")
        }
        return try underlying.readPreHash(entry: entry, sampleByteCount: sampleByteCount)
    }

    func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
        lock.withLock {
            fullHashReadPaths.append(entry.path)
        }
        if driftPaths.contains(entry.path) {
            throw SpaceGuardError.toctouMismatch(path: entry.path, reason: "模拟完整哈希读取中 mtime/size 发生漂移")
        }
        return try underlying.readFullSHA256(entry: entry, chunkSize: chunkSize)
    }
}

@Suite("SpaceGuardDedupe 四级流水线与保留策略测试")
struct DedupePipelineTests {
    private func makeTempDirectory(prefix: String = "SpaceGuardDedupeTests") throws -> URL {
        let base = FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCandidate(from url: URL) throws -> DedupeCandidateEntry {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "lstat", path: url.path, errnoCode: errno)
        }
        let resolved = url.resolvingSymlinksInPath().path
        let modifiedAt = Date(
            timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )
        return DedupeCandidateEntry(
            identity: FileIdentity(volumeID: UInt64(st.st_dev), fileID: UInt64(st.st_ino)),
            path: url.path,
            resolvedPath: resolved,
            entryType: .regularFile,
            logicalBytes: Int64(st.st_size),
            allocatedBytes: Int64(st.st_blocks) * 512,
            permissionState: .accessible,
            datalessState: .local,
            modifiedAt: modifiedAt
        )
    }

    @Test("硬链接不误报为重复文件，且混合重复组正确扣除硬链接物理占用")
    func hardLinksNotMisreportedAsDuplicates() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA1 = tempDir.appendingPathComponent("alpha.bin")
        let fileA2 = tempDir.appendingPathComponent("alpha_hardlink.bin")
        let payload = Data(repeating: 0xAB, count: 16_384)
        try payload.write(to: fileA1)
        try FileManager.default.linkItem(at: fileA1, to: fileA2)

        let entryA1 = try makeCandidate(from: fileA1)
        let entryA2 = try makeCandidate(from: fileA2)
        #expect(entryA1.identity == entryA2.identity)

        let spy = SpyContentReader()
        let pipeline = DedupePipelineActor(contentReader: spy)

        // 场景 1：仅存在同一物理实体的两个硬链接，绝不误报
        let hardLinkOnlyReport = await pipeline.runPipeline(entries: [entryA1, entryA2])
        #expect(hardLinkOnlyReport.groups.isEmpty)
        #expect(hardLinkOnlyReport.hardLinkOnlyCollapsedCount == 1)
        #expect(spy.preHashReadPaths.isEmpty)

        // 场景 2：新增独立物理实体 B（内容相同），应产出一个包含 2 个物理实体的重复组，且只按 1 个物理实体估算可释放
        let fileB = tempDir.appendingPathComponent("beta.bin")
        try payload.write(to: fileB)
        let entryB = try makeCandidate(from: fileB)
        #expect(entryB.identity != entryA1.identity)

        let mixedReport = await pipeline.runPipeline(entries: [entryA1, entryA2, entryB])
        #expect(mixedReport.groups.count == 1)
        let group = try #require(mixedReport.groups.first)
        #expect(group.clusters.count == 2)
        let hardLinkCluster = try #require(group.clusters.first { $0.identity == entryA1.identity })
        #expect(hardLinkCluster.paths.count == 2)
        #expect(group.estimatedReclaimableBytes == min(entryA1.allocatedBytes, entryB.allocatedBytes))
    }

    @Test("同大小不同内容在预哈希与完整 SHA-256 阶段精确淘汰")
    func sameSizeDifferentContentEliminatedAtPreHashAndFullHash() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let size = 20_480
        let baseData = Data((0..<size).map { UInt8($0 % 251) })

        // 文件 1 与文件 2 完全一致
        let same1 = tempDir.appendingPathComponent("same_1.dat")
        let same2 = tempDir.appendingPathComponent("same_2.dat")
        try baseData.write(to: same1)
        try baseData.write(to: same2)

        // 文件 3 仅头部第 10 字节不同 -> 应在 Stage 3 预哈希阶段淘汰
        var headDiffData = baseData
        headDiffData[10] ^= 0xFF
        let headDiff = tempDir.appendingPathComponent("same_head_diff.dat")
        try headDiffData.write(to: headDiff)

        // 文件 4 首尾 4 KiB 完全一致，仅中间字节不同 -> 通过 Stage 3，但在 Stage 4 完整 SHA-256 阶段淘汰
        var middleDiffData = baseData
        middleDiffData[size / 2] ^= 0xFF
        let middleDiff = tempDir.appendingPathComponent("same_middle_diff.dat")
        try middleDiffData.write(to: middleDiff)

        let entries = try [same1, same2, headDiff, middleDiff].map(makeCandidate(from:))
        let pipeline = DedupePipelineActor(sampleByteCount: 4096)
        let report = await pipeline.runPipeline(entries: entries)

        #expect(report.stage1CandidateCount == 4)
        #expect(report.stage2ClusterCount == 1)
        #expect(report.stage3PreHashBucketCount == 1)
        #expect(report.stage4ConfirmedGroupCount == 1)

        let group = try #require(report.groups.first)
        #expect(group.clusters.count == 2)
        let groupedPaths = Set(group.clusters.flatMap(\.paths))
        #expect(groupedPaths == Set([same1.path, same2.path]))
    }

    @Test("Dataless、特殊项、权限未知、零身份、缺真实路径与 Denylist 全部被 Stage 1 安全排除且绝不读取内容")
    func unsafeAndSpecialEntriesExcludedWithoutOpeningContent() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeHome = tempDir.appendingPathComponent("Home", isDirectory: true)
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let sshKey = sshDir.appendingPathComponent("id_rsa")
        try Data("PRIVATE-KEY".utf8).write(to: sshKey)

        let denylist = HardcodedDenylist(homeDirectory: fakeHome.path)
        let spy = SpyContentReader()
        let pipeline = DedupePipelineActor(contentReader: spy, denylist: denylist)

        let candidates: [DedupeCandidateEntry] = [
            // 非普通文件（目录、符号链接）
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 101),
                path: "/tmp/dir",
                resolvedPath: "/tmp/dir",
                entryType: .directory,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                permissionState: .accessible,
                datalessState: .local,
                modifiedAt: nil
            ),
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 102),
                path: "/tmp/link",
                resolvedPath: "/tmp/link",
                entryType: .symbolicLink,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                permissionState: .accessible,
                datalessState: .local,
                modifiedAt: nil
            ),
            // 零字节文件
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 103),
                path: "/tmp/empty.txt",
                resolvedPath: "/tmp/empty.txt",
                entryType: .regularFile,
                logicalBytes: 0,
                allocatedBytes: 0,
                permissionState: .accessible,
                datalessState: .local,
                modifiedAt: nil
            ),
            // 云占位文件（未本地驻留）
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 104),
                path: "/tmp/icloud.mov",
                resolvedPath: "/tmp/icloud.mov",
                entryType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 0,
                permissionState: .accessible,
                datalessState: .dataless,
                modifiedAt: nil
            ),
            // 权限未知
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 105),
                path: "/tmp/unknown_perm.dat",
                resolvedPath: "/tmp/unknown_perm.dat",
                entryType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                permissionState: .unknown,
                datalessState: .local,
                modifiedAt: nil
            ),
            // 零身份
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 0),
                path: "/tmp/zero_ino.dat",
                resolvedPath: "/tmp/zero_ino.dat",
                entryType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                permissionState: .accessible,
                datalessState: .local,
                modifiedAt: nil
            ),
            // 未确认真实路径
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
            // 命中 Denylist（~/.ssh/id_rsa）
            DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: 108),
                path: sshKey.path,
                resolvedPath: sshKey.path,
                entryType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                permissionState: .accessible,
                datalessState: .local,
                modifiedAt: nil
            )
        ]

        let report = await pipeline.runPipeline(entries: candidates)
        #expect(report.stage1CandidateCount == 0)
        #expect(report.groups.isEmpty)
        #expect(report.skippedEntries.count == candidates.count)
        #expect(spy.preHashReadPaths.isEmpty)
        #expect(spy.fullHashReadPaths.isEmpty)

        let reasons = Set(report.skippedEntries.map(\.reason))
        #expect(reasons.contains(.nonRegularFile))
        #expect(reasons.contains(.nonPositiveSize))
        #expect(reasons.contains(.notLocalDataless))
        #expect(reasons.contains(.permissionNotAccessible))
        #expect(reasons.contains(.zeroIdentity))
        #expect(reasons.contains(.missingResolvedPath))
        #expect(reasons.contains(.denylistBlocked))
    }

    @Test("读取过程中身份或大小变化立即判定失效剔除，绝不合入重复组")
    func identityDriftDuringReadInvalidatesCandidate() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let data = Data(repeating: 0x42, count: 8192)
        let fileA = tempDir.appendingPathComponent("a.bin")
        let fileB = tempDir.appendingPathComponent("b.bin")
        let fileC = tempDir.appendingPathComponent("c_drifted.bin")
        try data.write(to: fileA)
        try data.write(to: fileB)
        try data.write(to: fileC)

        let entryA = try makeCandidate(from: fileA)
        let entryB = try makeCandidate(from: fileB)
        let entryC = try makeCandidate(from: fileC)

        // 1. 注入替身模拟读取中漂移：fileC 被立即剔除，不进入任何重复组
        let spy = SpyContentReader(driftPaths: [fileC.path])
        let spyPipeline = DedupePipelineActor(contentReader: spy)
        let spyReport = await spyPipeline.runPipeline(entries: [entryA, entryB, entryC])

        #expect(spyReport.groups.count == 1)
        let group = try #require(spyReport.groups.first)
        #expect(group.clusters.count == 2)
        #expect(!group.clusters.flatMap(\.paths).contains(fileC.path))
        #expect(spyReport.skippedEntries.contains { $0.path == fileC.path && $0.reason == .identityDrift })

        // 2. 真实本地文件在扫描后被原地替换（fileID 或大小改变），LocalDedupeContentReader fstat 必须拦截
        let fileD = tempDir.appendingPathComponent("d_mutated.bin")
        try data.write(to: fileD)
        let staleEntryD = try makeCandidate(from: fileD)
        try Data(repeating: 0x99, count: 4096).write(to: fileD)

        let localPipeline = DedupePipelineActor(contentReader: LocalDedupeContentReader())
        let localReport = await localPipeline.runPipeline(entries: [entryA, staleEntryD])
        #expect(localReport.groups.isEmpty)
        #expect(localReport.skippedEntries.contains { $0.path == fileD.path && $0.reason == .identityDrift })
    }

    @Test("保留策略按目录优先级选择主保留项，且强保留校验禁止清空组内最后一项")
    func retentionPolicyAndMandatoryMinimumOneRetained() throws {
        let projectID = FileIdentity(volumeID: 1, fileID: 2001)
        let downloadsID = FileIdentity(volumeID: 1, fileID: 2002)
        let desktopID = FileIdentity(volumeID: 1, fileID: 2003)

        let clusterProject = HardLinkCluster(
            identity: projectID,
            paths: ["/tmp/Projects/demo/asset.png"],
            resolvedPaths: ["/tmp/Projects/demo/asset.png"],
            logicalBytes: 10_000,
            allocatedBytes: 12_288,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let clusterDownloads = HardLinkCluster(
            identity: downloadsID,
            paths: ["/tmp/Downloads/asset.png"],
            resolvedPaths: ["/tmp/Downloads/asset.png"],
            logicalBytes: 10_000,
            allocatedBytes: 12_288,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_200)
        )
        let clusterDesktop = HardLinkCluster(
            identity: desktopID,
            paths: ["/tmp/Desktop/a.png"],
            resolvedPaths: ["/tmp/Desktop/a.png"],
            logicalBytes: 10_000,
            allocatedBytes: 12_288,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )

        let group = DuplicateGroup(
            sha256Hex: String(repeating: "a", count: 64),
            logicalBytes: 10_000,
            clusters: [clusterProject, clusterDownloads, clusterDesktop],
            estimatedReclaimableBytes: 24_576
        )

        // 验证目录优先级策略优先保留 /tmp/Projects
        let decisions = RetentionPolicyEngine.buildInitialDecisions(
            for: [group],
            strategy: .preferDirectoryPriority(["/tmp/Projects"])
        )
        var decision = try #require(decisions[group.id])

        #expect(decision.retainedClusterID == projectID)
        #expect(decision.selectedForRemovalClusterIDs == Set([downloadsID, desktopID]))
        #expect(!RetentionPolicyEngine.canSelectForRemoval(clusterID: projectID, in: group, decision: decision))

        // 强保留校验：尝试强行勾选唯一未勾选的 projectID 必须被拒绝
        let rejected = RetentionPolicyEngine.toggleRemovalSelection(
            clusterID: projectID,
            in: group,
            currentDecision: decision
        )
        #expect(rejected.retainedClusterID == projectID)
        #expect(!rejected.selectedForRemovalClusterIDs.contains(projectID))
        #expect(rejected.selectedForRemovalClusterIDs.count == 2)

        // 若先取消勾选 downloadsID，此时存在两个未勾选实体，再勾选 projectID 则允许，并安全转移主保留权至 downloadsID
        decision = RetentionPolicyEngine.toggleRemovalSelection(
            clusterID: downloadsID,
            in: group,
            currentDecision: decision
        )
        #expect(RetentionPolicyEngine.canSelectForRemoval(clusterID: projectID, in: group, decision: decision))
        decision = RetentionPolicyEngine.toggleRemovalSelection(
            clusterID: projectID,
            in: group,
            currentDecision: decision
        )
        #expect(decision.selectedForRemovalClusterIDs.contains(projectID))
        #expect(decision.retainedClusterID == downloadsID)
        #expect(!RetentionPolicyEngine.canSelectForRemoval(clusterID: downloadsID, in: group, decision: decision))

        // 验证其余保留策略：最新修改、最早修改、最短路径
        #expect(
            RetentionPolicyEngine.selectRetainedCluster(in: group, strategy: .keepNewestModified) == downloadsID
        )
        #expect(
            RetentionPolicyEngine.selectRetainedCluster(in: group, strategy: .keepOldestModified) == projectID
        )
        #expect(
            RetentionPolicyEngine.selectRetainedCluster(in: group, strategy: .keepShortestPath) == desktopID
        )
    }
}
