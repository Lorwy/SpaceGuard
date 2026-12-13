import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardStorage
import Testing

@Suite
struct DiskDepthSnapshotTests {
    private typealias Batch = DiskDepthSnapshot
    private typealias Row = Batch.Row
    private let volume = UUID()
    private let root = FileIdentity(volumeID: 11, fileID: 1)

    private func row(_ path: String, _ ino: UInt64, _ bytes: Int64?, file: Bool = false) -> Row {
        Row(relativePath: path, identity: .init(volumeID: 11, fileID: ino),
            kind: file ? .file : .directory, allocatedBytes: bytes)
    }

    private func sample(_ second: Int, _ rows: [Row], depth: Int = 2, revision: Int = 1,
                        volumeID: UUID? = nil, path: String = "/") throws -> Batch {
        let time = Date(timeIntervalSince1970: TimeInterval(second))
        return try Batch(volumeUUID: volumeID ?? volume, rootIdentity: root, rootPath: path,
                         depth: depth, exclusionRevision: revision, startedAt: time, finishedAt: time, rows: rows)
    }

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    @Test func coverageAndReplacementDoNotInventMissingFiles() throws {
        let a = try sample(1, [row("", 1, nil), row("a", 2, nil), row("a/old", 3, 4),
                               row("b", 4, 1), row("b/f", 5, 1, file: true),
                               row("c", 9, 15), row("c/k", 8, 15)])
        let b = try sample(2, [row("", 1, nil), row("a", 2, nil), row("a/new", 10, 1),
                               row("b", 4, 3), row("b/f", 5, 3, file: true),
                               row("c", 7, 10), row("c/k", 8, 10)])
        let diff = try b.difference(from: a)
        #expect(diff.rootNetBytes == nil)
        #expect(diff.changes.map(\.entry.relativePath) == ["a", "a/new", "a/old", "b", "b/f", "c", "c/k"])
        #expect(diff.changes.map(\.evidence) == [.unknown, .unknown, .unknown, .net(2), .net(2), .replaced, .unknown])
    }

    @Test func byteExactPathsAndEmptyIntervals() throws {
        let composed = "\u{e9}", split = "e\u{301}"
        let a = try sample(1, [row("", 1, 4), row(composed, 3, 4, file: true)])
        let b = try sample(2, [row("", 1, 2), row(split, 3, 2, file: true)])
        let delta = try b.difference(from: a)
        #expect(delta.changes.map(\.evidence) == [.appeared(2), .disappeared(4)])
        #expect(delta.rootNetBytes == -2)
        #expect(throws: SpaceGuardError.self) { try a.difference(from: a) }
        #expect(throws: SpaceGuardError.self) { try a.difference(from: b) }
        #expect(throws: SpaceGuardError.self) { try sample(3, b.rows, depth: 6).difference(from: b) }
        #expect(throws: SpaceGuardError.self) { try sample(3, b.rows, revision: 2).difference(from: b) }
        #expect(throws: SpaceGuardError.self) { try sample(3, b.rows, volumeID: UUID()).difference(from: b) }
        #expect(throws: SpaceGuardError.self) { try sample(3, b.rows, path: "/other").difference(from: b) }
    }

    @Test func realDeniedBranchDoesNotEraseComparableSibling() throws {
        let area = try fixture()
        defer { try? FileManager.default.removeItem(at: area) }
        let missing = area.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        try Data([42]).write(to: missing.appendingPathComponent("former"))
        let sibling = area.appendingPathComponent("accessible")
        try Data(repeating: 1, count: 4_096).write(to: sibling)
        let first = try capture(area)
        try Data(repeating: 1, count: 32_768).write(to: sibling)
        guard chmod(missing.path, 0) == 0 else { throw invalid("fixture chmod") }
        defer { _ = chmod(missing.path, 0o700) }
        let second = try capture(area)
        let delta = try second.difference(from: first)
        #expect(delta.rootNetBytes == nil)
        #expect(delta.changes.map(\.entry.relativePath) == ["accessible", "blocked", "blocked/former"])
        #expect(delta.changes.map(\.evidence) == [.net(28_672), .unknown, .unknown])
    }

    @Test func rejectsUnverifiedRows() {
        let invalidRows: [[Row]] = [
            [], [row("", 1, 1)], [row("", 1, 0), row("d", 2, nil)],
            [row("", 1, 0), row("d", 2, 0), row("d", 3, 0)],
            [row("", 1, 0), row("d", 2, 0), row("e", 2, 0)],
            [row("", 1, 0), row("d/e", 2, 0)],
            [row("", 1, 0), row("d", 2, 0, file: true), row("d/e", 3, 0)],
            [row("", 1, 0), row("d", 2, 0), row("d/e", 3, 0), row("d/e/f", 4, 0)],
            [row("", 1, 4), row("a", 2, 2, file: true), row("b", 2, 2, file: true)],
            [row("", 1, 0), row("../bad", 3, 0)], [row("", 1, -1)],
            [row("", 1, 0), row("a", 3, .max, file: true), row("b", 4, 1, file: true)]
        ]
        for rows in invalidRows {
            #expect(throws: SpaceGuardError.self) { try sample(1, rows) }
        }
    }

    @Test func privateStoreIsBoundedAndRejectsForeignDatabase() async throws {
        let area = try fixture()
        defer { try? FileManager.default.removeItem(at: area) }
        let folder = area.appendingPathComponent(DiskDepthHistory.directoryName)
        let fm = FileManager.default
        try fm.createSymbolicLink(at: folder, withDestinationURL: area)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(applicationSupport: area) }
        try fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let db = folder.appendingPathComponent("depth.sqlite3")
        let old = try StorageActor(databaseURL: db)
        try await old.close()
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: db.path)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(applicationSupport: area) }
        let reopened = try StorageActor(databaseURL: db)
        try await reopened.close()
    }

    @Test func retentionRateLimitAndClearSurviveRestart() async throws {
        let area = try fixture()
        defer { try? FileManager.default.removeItem(at: area) }
        var last: Int64 = 0
        for n in 1...33 {
            let index = n
            let store = try DiskDepthHistory(applicationSupport: area) {
                Date(timeIntervalSince1970: TimeInterval(100 + index * 10))
            }
            last = try await store.append(sample(n, [row("", 1, 0)]))
            try await store.close()
        }
        let history = try DiskDepthHistory(applicationSupport: area) { Date(timeIntervalSince1970: 431) }
        let ids = try await history.records().map(\.id)
        #expect(ids.count == 32 && ids.first == last && ids.last == 2)
        await #expect(throws: SpaceGuardError.self) { try await history.snapshot(id: 1) }
        await #expect(throws: SpaceGuardError.self) { try await history.append(sample(45, [row("", 1, 0)])) }
        try await history.clear()
        #expect(try await history.records().isEmpty)
        try await history.close()
    }

    /// 只读本次创建的树：真实块数、硬链接、同名换对象与边界下聚合；未注入采集时间。
    @Test func realDiskBeforeAndAfter() async throws {
        let support = try fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: support) }
        let base = support.appendingPathComponent("fixture", isDirectory: true)
        let nested = base.appendingPathComponent("a/b/c/d/e", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let earlier = base.appendingPathComponent("a/b/c/file")
        let boundary = base.appendingPathComponent("a/b/c/d/file")
        let deep = nested.appendingPathComponent("hidden")
        try Data(repeating: 1, count: 4_096).write(to: earlier)
        try fm.linkItem(at: earlier, to: base.appendingPathComponent("z"))
        try Data(repeating: 2, count: 8_192).write(to: boundary)
        try Data(repeating: 3, count: 16_384).write(to: deep)
        let first = try capture(base)
        let writer = try DiskDepthHistory(applicationSupport: support)
        let firstID = try await writer.append(first)
        try await writer.close()
        let oldCopy = support.appendingPathComponent("old-copy")
        try fm.moveItem(at: boundary, to: oldCopy)
        try Data(repeating: 4, count: 32_768).write(to: boundary)
        try Data(repeating: 5, count: 65_536).write(to: deep)
        try Data(repeating: 6, count: 131_072).write(to: earlier)
        try Data(repeating: 7, count: 16_384).write(to: base.appendingPathComponent("a/b/c/d/new"))
        let second = try capture(base)
        // 写入节流是真实的；两次实采之间无需篡改系统时间或伪造历史。
        try await Task.sleep(for: .seconds(10))
        let reopened = try DiskDepthHistory(applicationSupport: support)
        let secondID = try await reopened.append(second)
        let diff = try await reopened.difference(from: firstID, to: secondID)
        let restored = try await reopened.snapshot(id: secondID)
        let changes = Dictionary(uniqueKeysWithValues: diff.changes.map { ($0.entry.relativePath, $0.evidence) })
        #expect(restored.rows.allSatisfy { !$0.relativePath.contains("hidden") })
        #expect(changes["a/b/c/d/file"] == .replaced)
        #expect(changes["a/b/c/d/new"] == .appeared(16_384))
        #expect(changes["a/b/c/d/e"] == .net(49_152))
        #expect(changes["a/b/c/file"] == .net(126_976))
        #expect(changes["z"] == nil)
        #expect(diff.rootNetBytes == 217_088)
        try await reopened.close()
    }

    private func capture(_ base: URL) throws -> Batch {
        let started = Date()
        var rows: [Row] = []
        var files = Set<FileIdentity>()
        func walk(_ url: URL, path: String, level: Int) throws -> Int64? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw invalid("fixture stat") }
            let id = FileIdentity(volumeID: UInt64(info.st_dev), fileID: info.st_ino)
            let directory = info.st_mode & S_IFMT == S_IFDIR
            var total: Int64 = 0
            var complete = true
            if directory {
                if access(url.path, R_OK | X_OK) == 0 {
                    for child in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                        let relative = path.isEmpty ? child : path + "/" + child
                        if let amount = try walk(url.appendingPathComponent(child), path: relative, level: level + 1) {
                            total += amount
                        } else { complete = false }
                    }
                } else if errno == EACCES { complete = false }
                else { throw invalid("fixture access") }
            } else if files.insert(id).inserted {
                total = info.st_blocks * 512
            }
            if level <= 5 {
                rows.append(Row(relativePath: path, identity: id, kind: directory ? .directory : .file,
                                allocatedBytes: complete ? total : nil))
            }
            return complete ? total : nil
        }
        _ = try walk(base, path: "", level: 0)
        let root = try #require(rows.last)
        let uuid = try #require(try base.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        return try Batch(volumeUUID: #require(UUID(uuidString: uuid)), rootIdentity: root.identity,
                         rootPath: base.path, startedAt: started, finishedAt: Date(), rows: rows)
    }
}
