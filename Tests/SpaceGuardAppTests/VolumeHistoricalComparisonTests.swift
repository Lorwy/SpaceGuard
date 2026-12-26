import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardScanner
@testable import SpaceGuardStorage
import Testing

struct VolumeHistoricalComparisonTests {
    private func temporary() throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    @Test func historyRanksGrowthAndPresenceSeparatelyAndKeepsFive() throws {
        func change(_ path: String, _ evidence: DiskDepthSnapshot.Change.Evidence) -> DiskDepthSnapshot.Change {
            .init(entry: .init(relativePath: path, identity: .init(volumeID: 1, fileID: 2),
                               kind: .directory, allocatedBytes: 1), evidence: evidence)
        }

        let growing = (1...7).map { change("growth-\($0)", .net(Int64($0))) }
        let appeared = (1...6).map { change("new-\($0)", .appeared(Int64($0 * 100))) }
        let ties = [change("\u{E9}", .net(7)), change("e\u{301}", .net(7))]
        let other = [change("unknown", .unknown), change("replaced", .replaced),
                     change("smaller", .net(-1000)), change("gone", .disappeared(1000))]
        let ranked = try VolumeHistoryRanking(Array((appeared + growing + ties + other).reversed()))
        #expect(ranked.growing.map { Array($0.entry.relativePath.utf8) } ==
            ["e\u{301}", "growth-7", "\u{E9}", "growth-6", "growth-5"].map { Array($0.utf8) })
        #expect(ranked.appeared.map(\.entry.relativePath) == ["new-6", "new-5", "new-4", "new-3", "new-2"])
        let none = try VolumeHistoryRanking(other)
        #expect(none.growing.isEmpty && none.appeared.isEmpty)
    }

    @Test func rankingNeverPromotesDescendantsPastTheirParentEvidence() throws {
        func change(_ path: String, _ evidence: DiskDepthSnapshot.Change.Evidence) -> DiskDepthSnapshot.Change {
            .init(entry: .init(relativePath: path, identity: .init(volumeID: 1, fileID: 2),
                               kind: .directory, allocatedBytes: 1), evidence: evidence)
        }
        let changes = [
            change("", .net(100)), change("unknown", .unknown), change("unknown/child", .net(70)),
            change("smaller", .net(-5)), change("smaller/child", .net(30)),
            change("unchanged/new", .appeared(20)), change("new/file", .appeared(40))
        ]
        let deepOnly = try VolumeHistoryRanking(changes)
        #expect(deepOnly.growing.isEmpty && deepOnly.hasDeeperGrowth)
        #expect(deepOnly.appeared.isEmpty && deepOnly.hasDeeperAppeared)
    }

    @Test func branchFilterSeparatesExactPathsAndPaginatesRecordedDescendants() throws {
        typealias Change = DiskDepthSnapshot.Change
        func change(_ path: String, _ evidence: Change.Evidence, directory: Bool = false) -> Change {
            .init(entry: .init(relativePath: path, identity: .init(volumeID: 1, fileID: 2),
                               kind: directory ? .directory : .file, allocatedBytes: 1), evidence: evidence)
        }
        let root = change("", .unknown, directory: true)
        let samePrefix = [change("Projects-old", .net(40), directory: true), change("Projects-old/a", .net(40))]
        let files = (0..<103).map { change("Projects/deeper/row-\($0)", .unknown) }
        let entries = [root] + samePrefix + files + [
            change("Projects/added", .appeared(4)), change("Projects/removed", .disappeared(4)),
            change("e\u{301}/a", .net(1)), change("\u{e9}/a", .net(2)),
            change("root-file", .appeared(1))
        ]
        let index = try VolumeHistoryBranches(entries)
        #expect(index.branches == ["Projects", "Projects-old", "e\u{301}", "\u{e9}"].map { Data($0.utf8) })
        let branch = Data("Projects".utf8)
        #expect(index.count(in: branch) == 105)
        #expect(index.range(in: branch, page: 0) == 0..<100)
        #expect(index.range(in: branch, page: 1) == 100..<105)
        #expect(index.indices(in: branch, page: 0) == Array(3..<103))
        #expect(index.indices(in: branch, page: 1) == Array(103..<108))
        #expect(index.indices(in: branch, page: 2).isEmpty)
        #expect(index.indices(in: nil, page: 0).first == 0)
        #expect(index.indices(in: Data("Project".utf8), page: 0).isEmpty)
    }

    /// 一条过深的树只让它自身及祖先未知；相邻的完整目录仍可建立基线并记录新增。
    @Test func deepSubtreeDoesNotBlockHealthyVolumeBranches() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let deep = root.appendingPathComponent(String(repeating: "d/", count: 48))
        let healthy = root.appendingPathComponent("healthy")
        for directory in [deep, healthy] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data(repeating: 3, count: 4_096).write(to: deep.appendingPathComponent("hidden"))
        let target = try VolumeScanTarget.withRoot(root.path, requireMount: false) { _, value in value }
        let before = try VolumeScan.measure(target, depth: 5, requireMount: false)
        #expect(before.boundaries[.budget] == 1)
        let prior = try VolumeSnapshotBridge.snapshot(before)

        let file = healthy.appendingPathComponent("new")
        try Data(repeating: 5, count: 65_536).write(to: file)
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        let bytes = Int64(info.st_blocks) * 512
        try #require(bytes > 0)
        let after = try VolumeScan.measure(target, depth: 5, requireMount: false)
        let current = try VolumeSnapshotBridge.snapshot(after)
        let partial = current.rows.filter { $0.relativePath.isEmpty || $0.relativePath.hasPrefix("d") }
        #expect(partial.count == 6)
        #expect(partial.allSatisfy { $0.allocatedBytes == nil })
        let summary = try VolumeSnapshotBridge.Summary(current, prior: prior)
        #expect(summary.net == nil)
        #expect(summary.uncertain == 5)
        #expect(summary.changes.map(\.path) == ["healthy", "healthy/new"])
        #expect(summary.changes.map(\.appeared) == [false, true])
        #expect(summary.changes.map(\.bytes) == [bytes, bytes])

        // 同时耗尽全局明细预算时仍拒存，不能把截断快照误作可比较的局部缺口。
        let truncated = try VolumeScan.measure(target, depth: 5, requireMount: false, limit: 2)
        #expect(throws: VolumeSnapshotBridge.Failure.self) { try VolumeSnapshotBridge.snapshot(truncated) }
    }

    /// 用同一卷上的真实文件和持久化快照证明另一个分支不会被挤出摘要。
    @Test func realCompetingBranchesRemainVisibleAndKeepExactDetails() async throws {
        let support = try temporary()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appendingPathComponent("tree")
        for dir in ["Projects/A/B/C", "Downloads"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(dir),
                                                    withIntermediateDirectories: true)
        }
        let target = try VolumeScanTarget.withRoot(root.path, requireMount: false) { _, value in value }
        let uuid = try #require(target.volumeUUID)
        let history = try DiskDepthHistory(applicationSupport: support)
        let scope = VolumeHistoryScope(target, depth: 5)
        let project = root.appendingPathComponent("Projects/A/B/C/payload")
        let download = root.appendingPathComponent("Downloads/payload")
        let new = root.appendingPathComponent("new-at-root")
        let nested = root.appendingPathComponent("Projects/A/B/C/new-below-root")
        for file in [project, download] { try Data(repeating: 19, count: 4_096).write(to: file) }

        func bytes(_ url: URL) throws -> Int64 {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            return Int64(info.st_blocks) * 512
        }
        func capture() async throws {
            let report = try VolumeScan.measure(target, depth: 5, requireMount: false)
            let batch = try DiskDepthSnapshot(
                volumeUUID: uuid, rootIdentity: report.rootIdentity, rootPath: report.rootPath, depth: report.depth,
                exclusionRevision: report.exclusionRevision, startedAt: report.startedAt, finishedAt: report.finishedAt,
                rows: report.rows.map {
                    .init(relativePath: $0.relativePath, identity: $0.identity,
                          kind: $0.kind == .directory ? .directory : .file, allocatedBytes: $0.allocatedBytes)
                })
            _ = try await history.append(batch)
        }
        let (beforeProject, beforeDownload) = try (bytes(project), bytes(download))
        try await capture()
        try await Task.sleep(for: .milliseconds(10_100))
        let mib = 1_048_576
        for (file, count) in [(project, 16 * mib), (download, 4 * mib)] {
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            try writer.seekToEnd()
            try writer.write(contentsOf: Data(repeating: 74, count: count))
        }
        try Data(repeating: 11, count: 32_768).write(to: new)
        try Data(repeating: 21, count: 65_536).write(to: nested)
        try await capture()

        let snapshots = try await scope.headers(history)
        try #require(snapshots.count == 2)
        let diff = try await scope.compare(history, from: snapshots[1], to: snapshots[0])
        let (projectBytes, downloadBytes, rootNew, nestedBytes) = try
            (bytes(project) - beforeProject, bytes(download) - beforeDownload, bytes(new), bytes(nested))
        let ranked = try VolumeHistoryRanking(diff.changes)
        #expect(ranked.growing.map(\.entry.relativePath) == ["Projects", "Downloads"])
        #expect(ranked.growing.map(\.evidence) == [.net(projectBytes + nestedBytes), .net(downloadBytes)])
        #expect(diff.rootNetBytes == projectBytes + downloadBytes + rootNew + nestedBytes)
        #expect(ranked.appeared.map(\.entry.relativePath) == ["new-at-root"])
        #expect(ranked.hasDeeperGrowth && ranked.hasDeeperAppeared)
        #expect(diff.changes.contains { $0.entry.relativePath == "Projects/A/B/C/payload" && $0.evidence == .net(projectBytes) })
        #expect(diff.changes.contains { $0.entry.relativePath == "Projects/A/B/C/new-below-root" && $0.evidence == .appeared(nestedBytes) })
        let branches = try VolumeHistoryBranches(diff.changes)
        let scoped = branches.indices(in: Data("Projects".utf8), page: 0).map { diff.changes[$0] }
        #expect(scoped.contains { $0.entry.relativePath == "Projects/A/B/C/new-below-root" })
        #expect(scoped.allSatisfy { $0.entry.relativePath == "Projects" || $0.entry.relativePath.hasPrefix("Projects/") })

        try await history.close()
    }

    @Test func rejectInvalidAndOverlappingSelections() {
        let target = VolumeScanTarget(rootPath: "/Volumes/A", rootIdentity: .init(volumeID: 5, fileID: 2),
                                      volumeUUID: UUID())
        let scope = VolumeHistoryScope(target, depth: 5)
        func item(_ id: Int64, _ start: Double, _ end: Double, depth: Int = 5) -> VolumeHistoryScope.Header {
            .init(id: id, scope: VolumeHistoryScope(target, depth: depth),
                  start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end), count: 1)
        }
        let a = item(1, 1, 3), b = item(2, 3, 4)
        #expect(VolumeHistoryScope.valid(a, b))
        #expect(!VolumeHistoryScope.valid(a, a))
        #expect(!VolumeHistoryScope.valid(b, a))
        #expect(!VolumeHistoryScope.valid(a, item(3, 2, 5)))
        #expect(!VolumeHistoryScope.valid(a, item(4, 4, 5, depth: 6)))
        #expect(scope != VolumeHistoryScope(target, depth: 5, revision: 2))
    }

    @Test func exactScopeAndOldDepthRemainIsolated() async throws {
        let support = try temporary()
        defer { try? FileManager.default.removeItem(at: support) }
        let uuid = UUID()
        let root = FileIdentity(volumeID: 7, fileID: 1)
        let path = "/Volumes/\u{e9}"
        let target = VolumeScanTarget(rootPath: path, rootIdentity: root, volumeUUID: uuid)
        let scope = VolumeHistoryScope(target, depth: 5)
        for i in 0..<7 {
            let now = Date(timeIntervalSince1970: Double(100 + i * 11))
            let history = try DiskDepthHistory(applicationSupport: support, clock: { now })
            let identity = i == 5 ? FileIdentity(volumeID: 7, fileID: 2) : root
            let batch = try DiskDepthSnapshot(
                volumeUUID: i == 1 ? UUID() : uuid, rootIdentity: identity,
                rootPath: i == 2 ? "/Volumes/e\u{301}" : path, depth: i == 3 ? 6 : 5,
                exclusionRevision: i == 4 ? 2 : 1, startedAt: now, finishedAt: now,
                rows: [.init(relativePath: "", identity: identity, kind: .directory, allocatedBytes: nil)]
            )
            _ = try await history.append(batch)
            try await history.close()
        }
        let reader = try DiskDepthHistory(applicationSupport: support)
        let headers = try await scope.headers(reader)
        #expect(headers.map(\.id) == [7, 1])
        let other = VolumeHistoryScope(target, depth: 6)
        let otherHeaders = try await other.headers(reader)
        #expect(otherHeaders.map(\.id) == [4])
        let first = try #require(headers.last), last = try #require(headers.first)
        let partial = try await scope.compare(reader, from: first, to: last)
        #expect(partial.rootNetBytes == nil)
        await #expect(throws: VolumeHistoryScope.Unavailable.self) {
            try await other.compare(reader, from: first, to: last)
        }
        #expect(try await reader.records().count == 7)
        try await reader.close()
    }

    /// 提供本次随机挂载的专用卷时直接走正式卷入口；普通运行仅扫描本测试新建的空目录。
    @Test func threeActualCapturesAndExpiredSelection() async throws {
        let support = try temporary()
        defer { try? FileManager.default.removeItem(at: support) }
        let root: URL
        let target: VolumeScanTarget
        let volume = ProcessInfo.processInfo.environment["SG_HISTORY_VOLUME_451"]
        if let volume {
            let token = try #require(UUID(uuidString: volume))
            try #require(token.uuidString == volume)
            root = URL(fileURLWithPath: "/Volumes/SGHistory-" + token.uuidString)
            target = try VolumeScanTarget.select(root)
        } else {
            root = support.appendingPathComponent("tree")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            target = try VolumeScanTarget.withRoot(root.path, requireMount: false) { _, value in value }
        }
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let uuid = try #require(target.volumeUUID)
        let history = try DiskDepthHistory(applicationSupport: support)
        let scope = VolumeHistoryScope(target, depth: 5)
        var totals = [Int64]()
        var dates = [Date]()
        for i in 1...3 {
            if i > 1 { try await Task.sleep(for: .milliseconds(10_100)) }
            let file = dir.appendingPathComponent("sample-\(i)")
            try Data(repeating: 42, count: 37_003 * i).write(to: file, options: .withoutOverwriting)
            var info = stat()
            try #require(lstat(file.path, &info) == 0)
            totals.append((totals.last ?? 0) + Int64(info.st_blocks) * 512)
            let report = try volume == nil ? VolumeScan.measure(target, depth: 5, requireMount: false) :
                VolumeScan.capture(target, depth: 5)
            dates.append(report.finishedAt)
            let batch = try DiskDepthSnapshot(
                volumeUUID: uuid, rootIdentity: report.rootIdentity, rootPath: report.rootPath, depth: report.depth,
                exclusionRevision: report.exclusionRevision, startedAt: report.startedAt, finishedAt: report.finishedAt,
                rows: report.rows.map {
                    .init(relativePath: $0.relativePath, identity: $0.identity,
                          kind: $0.kind == .directory ? .directory : .file, allocatedBytes: $0.allocatedBytes)
                }
            )
            _ = try await history.append(batch)
        }
        let values = try await scope.headers(history)
        try #require(values.count == 3)
        for (index, item) in values.reversed().enumerated() {
            #expect(abs(item.end.timeIntervalSince(dates[index])) < 0.000_001)
        }
        for earlier in [0, 1] {
            let old = values[2 - earlier], last = values[0]
            let diff = try await scope.compare(history, from: old, to: last)
            let changed = try #require(diff.changes.first { $0.entry.relativePath == dir.lastPathComponent })
            let expected = totals[2] - totals[earlier]
            #expect(changed.evidence == .net(expected))
            let ranking = try VolumeHistoryRanking(diff.changes)
            #expect(ranking.growing.first?.entry.relativePath == dir.lastPathComponent)
            #expect(ranking.growing.first?.evidence == .net(expected))
            #expect(ranking.appeared.isEmpty && ranking.hasDeeperAppeared)
            #expect(diff.changes.contains { $0.entry.relativePath.hasSuffix("/sample-3") })
            if volume != nil { print("APFS history #\(old.id)→#\(last.id) bytes=\(expected)") }
        }
        try await history.clear()
        await #expect(throws: VolumeHistoryScope.Unavailable.self) {
            try await scope.compare(history, from: values[2], to: values[0])
        }
        #expect(try await scope.headers(history).isEmpty)
        try await history.close()
    }
}
