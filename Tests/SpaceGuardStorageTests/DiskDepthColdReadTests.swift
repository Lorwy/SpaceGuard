import CryptoKit
import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardStorage
import Testing

struct DiskDepthColdReadTests {
    private let fm = FileManager.default

    private func makeSupport() throws -> URL {
        let area = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: area, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return area
    }

    private func folder(_ area: URL) -> URL {
        area.appendingPathComponent(DiskDepthHistory.directoryName)
    }

    private func file(_ area: URL, _ suffix: String = "") -> URL {
        folder(area).appendingPathComponent("depth.sqlite3" + suffix)
    }

    private func prepare(_ area: URL) async throws {
        let writer = try DiskDepthHistory(applicationSupport: area)
        try await writer.close()
    }

    private struct Stamp: Equatable {
        let inode: UInt64
        let bytes: Int64
        let seconds: Int
        let nanoseconds: Int
        let digest: Data
    }

    private func inventory(_ directory: URL) throws -> [String: Stamp] {
        var stamps = [String: Stamp]()
        for name in [""] + (try fm.contentsOfDirectory(atPath: directory.path)) {
            let url = name.isEmpty ? directory : directory.appendingPathComponent(name)
            var meta = stat()
            guard lstat(url.path, &meta) == 0 else { throw invalid("missing item") }
            let data = name.isEmpty ? Data() : try Data(contentsOf: url)
            stamps[name] = Stamp(inode: meta.st_ino, bytes: meta.st_size, seconds: meta.st_mtimespec.tv_sec,
                                 nanoseconds: meta.st_mtimespec.tv_nsec, digest: Data(SHA256.hash(data: data)))
        }
        return stamps
    }

    @Test func missingAndUncommittedSideFilesAreUntouched() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        #expect(try fm.contentsOfDirectory(atPath: area.path).isEmpty)
        try fm.createDirectory(at: folder(area), withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let wal = file(area, "-wal")
        try Data([7]).write(to: wal)
        #expect(chmod(wal.path, 0o600) == 0)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        #expect(!fm.fileExists(atPath: file(area).path))
        try fm.removeItem(at: wal)
        try await prepare(area)
        for suffix in ["-wal", "-shm", "-journal", ".other"] {
            let side = file(area, suffix)
            try Data([42]).write(to: side)
            #expect(chmod(side.path, 0o600) == 0)
            let before = try inventory(folder(area))
            #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
            #expect(try inventory(folder(area)) == before)
            try fm.removeItem(at: side)
        }
    }

    @Test func writerExclusionPrivateModeAndLinks() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }
        let writer = try DiskDepthHistory(applicationSupport: area)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        try await writer.close()
        let valid = try DiskDepthHistory(readOnlySupport: area)
        try await valid.close()
        let db = file(area)
        let alias = area.appendingPathComponent("alias")
        try fm.linkItem(at: db, to: alias)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        try fm.removeItem(at: alias)
        #expect(chmod(db.path, 0o644) == 0)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        #expect(chmod(db.path, 0o600) == 0)
        try fm.moveItem(at: db, to: alias)
        try fm.createSymbolicLink(at: db, withDestinationURL: alias)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        try fm.removeItem(at: db)
        try fm.moveItem(at: alias, to: db)
        try fm.moveItem(at: folder(area), to: alias)
        try fm.createSymbolicLink(at: folder(area), withDestinationURL: alias)
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
    }

    @Test func coldComparisonDoesNotCrossVolumeOrRootIdentity() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }
        let volume = UUID()
        for index in 0...2 {
            let now = Date(timeIntervalSince1970: 100 + Double(index) * 11)
            let writer = try DiskDepthHistory(applicationSupport: area, clock: { now })
            let root = FileIdentity(volumeID: 3, fileID: index == 2 ? 7 : 4)
            let sample = try DiskDepthSnapshot(
                volumeUUID: index == 1 ? UUID() : volume, rootIdentity: root, rootPath: "/Volumes/Fixture",
                startedAt: now, finishedAt: now,
                rows: [.init(relativePath: "", identity: root, kind: .directory, allocatedBytes: 0)]
            )
            _ = try await writer.append(sample)
            try await writer.close()
        }
        let reader = try DiskDepthHistory(readOnlySupport: area)
        await #expect(throws: SpaceGuardError.self) { try await reader.difference(from: 1, to: 2) }
        await #expect(throws: SpaceGuardError.self) { try await reader.difference(from: 1, to: 3) }
        try await reader.close()
    }

    @Test func refuseSchemaChangesAndOversizedImage() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }
        try await prepare(area)
        let db = file(area)
        let connection = try SQLiteDatabase(url: db)
        try connection.execute("PRAGMA user_version = 2")
        try connection.close()
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        let changed = try SQLiteDatabase(url: db)
        try changed.execute("PRAGMA user_version = 1; ALTER TABLE members ADD COLUMN extra INTEGER")
        try changed.close()
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
        let handle = try FileHandle(forWritingTo: db)
        try handle.truncate(atOffset: 121 * 1_024 * 1_024)
        try handle.close()
        #expect(throws: SpaceGuardError.self) { try DiskDepthHistory(readOnlySupport: area) }
    }

    /// 严格只测本轮自建根及其唯一文件，记录系统卷 UUID、身份、分配块和实际时间。
    private func capture(_ root: URL, file: URL) throws -> DiskDepthSnapshot {
        let start = Date()
        let string = try #require(root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let volume = try #require(UUID(uuidString: string))
        var directory = stat()
        var data = stat()
        guard lstat(root.path, &directory) == 0, lstat(file.path, &data) == 0 else { throw invalid("fixture") }
        let id = FileIdentity(volumeID: UInt64(UInt32(bitPattern: directory.st_dev)), fileID: directory.st_ino)
        let item = FileIdentity(volumeID: UInt64(UInt32(bitPattern: data.st_dev)), fileID: data.st_ino)
        let bytes = Int64(data.st_blocks) * 512
        return try DiskDepthSnapshot(volumeUUID: volume, rootIdentity: id, rootPath: root.path,
                                     startedAt: start, finishedAt: Date(), rows: [
                                        .init(relativePath: "", identity: id, kind: .directory, allocatedBytes: bytes),
                                        .init(relativePath: file.lastPathComponent, identity: item, kind: .file,
                                              allocatedBytes: bytes)
                                     ])
    }

    @Test func realSamplesColdOpenNoChanges() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }
        var base = area
        if let token = ProcessInfo.processInfo.environment["SG_COLD_VOLUME_457"] {
            try #require(UUID(uuidString: token)?.uuidString == token)
            base = URL(fileURLWithPath: "/Volumes/SGCold-" + token)
        }
        let root = base.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let data = root.appendingPathComponent("blocks")
        try Data(repeating: 77, count: 4_096).write(to: data)
        let writer = try DiskDepthHistory(applicationSupport: area)
        let first = try capture(root, file: data)
        let a = try await writer.append(first)
        try await Task.sleep(for: .milliseconds(10_100))
        let handle = try FileHandle(forWritingTo: data)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 42, count: 131_072))
        try handle.close()
        let last = try capture(root, file: data)
        let b = try await writer.append(last)
        try await writer.close()
        let before = try inventory(folder(area))
        let reader = try DiskDepthHistory(readOnlySupport: area)
        let records = try await reader.records()
        #expect(records.map(\.id) == [b, a])
        #expect(records.first?.volumeUUID == first.volumeUUID)
        #expect(records.first?.rootIdentity == last.rootIdentity)
        let date = try #require(records.last?.finishedAt)
        #expect(abs(date.timeIntervalSince(first.finishedAt)) < 0.000_001)
        let delta = try await reader.difference(from: a, to: b)
        let expected = try #require(last.difference(from: first).rootNetBytes)
        #expect(expected > 0 && delta.rootNetBytes == expected)
        await #expect(throws: SpaceGuardError.self) { try await reader.clear() }
        await #expect(throws: SpaceGuardError.self) { try await reader.append(last) }
        try await reader.close()
        #expect(try inventory(folder(area)) == before)
        let writable = try DiskDepthHistory(applicationSupport: area)
        #expect(try await writable.records().count == 2)
        try await writable.close()
        if base != area { print("APFS cold net=\(expected) records=\(records.count) entries=\(before.count - 1)") }
    }
}
