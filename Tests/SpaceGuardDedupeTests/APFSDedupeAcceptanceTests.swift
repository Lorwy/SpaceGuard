import CryptoKit
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardDedupe
import XCTest

final class APFSDedupeAcceptanceTests: XCTestCase {
    func testAPFSNormalHardLinkAliasesAloneNeverReadContentOrFormGroup() async throws {
        let fixture = try APFSFixture()
        defer { fixture.cleanup() }
        let original = try fixture.write("01-original.bin", bytes: Data(repeating: 0xA1, count: 8192))
        let alias = try fixture.link("02-alias.bin", to: original)
        let entries = try [original, alias].map(fixture.snapshot)
        XCTAssertEqual(entries[0].identity, entries[1].identity)
        XCTAssertEqual(entries.map(\.linkCount), [2, 2])

        let reader = FixtureContentReader(entries: entries)
        let report = await fixture.run(entries, reader: reader)
        XCTAssertEqual(report.stage1CandidateCount, 2)
        XCTAssertEqual(report.stage2BucketCount, 1)
        XCTAssertEqual(report.hardLinkOnlyCollapsedCount, 1)
        XCTAssertEqual(report.stage3PreHashBucketCount, 0)
        XCTAssertEqual(report.stage4ConfirmedGroupCount, 0)
        XCTAssertTrue(report.groups.isEmpty)
        XCTAssertTrue(report.skippedEntries.isEmpty)
        XCTAssertTrue(reader.trace(.preHash).isEmpty)
        XCTAssertTrue(reader.trace(.fullHash).isEmpty)
    }

    func testAPFSIndependentCopiesAndTwoEqualSizeContentDifferencesTakeExpectedHashPaths() async throws {
        let fixture = try APFSFixture()
        defer { fixture.cleanup() }
        let originalBytes = Data(repeating: 0xA1, count: 12_288)
        var differentHead = originalBytes
        differentHead[0] = 0xB2
        var differentMiddle = originalBytes
        differentMiddle[6_144] = 0xC3
        let original = try fixture.write("01-original.bin", bytes: originalBytes)
        let alias = try fixture.link("02-alias.bin", to: original)
        let copy = try fixture.write("03-independent-copy.bin", bytes: originalBytes)
        let head = try fixture.write("04-different-head.bin", bytes: differentHead)
        let middle = try fixture.write("05-different-middle.bin", bytes: differentMiddle)

        let entries = try [original, alias, copy, head, middle].map(fixture.snapshot)
        let reader = FixtureContentReader(entries: entries)
        let report = await fixture.run(entries, reader: reader)

        XCTAssertEqual(Set(entries.map(\.logicalBytes)), [12_288])
        XCTAssertEqual(Set(entries.map(\.identity)).count, 4)
        XCTAssertEqual(entries[0].identity, entries[1].identity)
        XCTAssertEqual(entries.map(\.linkCount), [2, 2, 1, 1, 1])
        XCTAssertEqual(report.stage1CandidateCount, 5)
        XCTAssertEqual(report.stage2BucketCount, 1)
        XCTAssertEqual(report.stage3PreHashBucketCount, 1)
        XCTAssertEqual(report.stage4ConfirmedGroupCount, 1)
        XCTAssertTrue(report.skippedEntries.isEmpty)
        XCTAssertEqual(reader.trace(.preHash).sorted(), [original.path, copy.path, head.path, middle.path].sorted())
        XCTAssertEqual(reader.trace(.fullHash).sorted(), [original.path, copy.path, middle.path].sorted())

        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(Set(group.clusters.map(\.identity)), Set([entries[0].identity, entries[2].identity]))
        XCTAssertEqual(group.sha256Hex, FixtureContentReader.hex(SHA256.hash(data: originalBytes)))
        let hardLinkCluster = try XCTUnwrap(group.clusters.first { $0.identity == entries[0].identity })
        XCTAssertEqual(hardLinkCluster.paths, [original.path, alias.path])
        XCTAssertEqual(hardLinkCluster.allocatedBytes, entries[0].allocatedBytes)
        XCTAssertNil(report.totalEstimatedReclaimableBytes, "未测 APFS 共享块，不能承诺可释放量")
    }

    func testAlreadyInvalidSnapshotNeverContributesToConfirmedDuplicates() async throws {
        let root = "/VirtualDedupe68"
        let entries = (1...3).map { id in
            let path = "\(root)/candidate-\(id).bin"
            return DedupeCandidateEntry(
                identity: FileIdentity(volumeID: 1, fileID: UInt64(id)), path: path, resolvedPath: path,
                entryType: .regularFile, logicalBytes: 1024, allocatedBytes: 4096,
                permissionState: .accessible, datalessState: .local, modifiedAt: nil, linkCount: 1
            )
        }
        let invalid = entries[2]
        let reader = InvalidSnapshotReader(invalidIdentity: invalid.identity)
        let report = await DedupePipelineActor(
            contentReader: reader, denylist: HardcodedDenylist(homeDirectory: root + "/home")
        ).runPipeline(entries: entries)
        XCTAssertEqual(report.stage3PreHashBucketCount, 1)
        XCTAssertEqual(report.stage4ConfirmedGroupCount, 1)
        XCTAssertEqual(report.groups.flatMap(\.clusters).flatMap(\.paths).sorted(), entries.prefix(2).map(\.path))
        XCTAssertEqual(report.skippedEntries.map(\.path), [invalid.path])
        XCTAssertEqual(report.skippedEntries.map(\.reason), [.identityDrift])
    }
}

/// 仅注入已经失效的状态；不创建、修改、替换或读取任何真实文件。
private struct InvalidSnapshotReader: DedupeContentReading {
    let invalidIdentity: FileIdentity

    func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
        "synthetic-prehash"
    }

    func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
        if entry.identity == invalidIdentity {
            throw SpaceGuardError.toctouMismatch(path: entry.path, reason: "合成的已失效快照")
        }
        return "synthetic-full-hash"
    }
}

private struct APFSFixture: Sendable {
    let root: URL

    init() throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        var filesystem = statfs()
        let volumeProbe = Darwin.open(temporary.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard volumeProbe >= 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "openFixtureVolume", path: temporary.path, errnoCode: errno)
        }
        defer { _ = Darwin.close(volumeProbe) }
        guard fstatfs(volumeProbe, &filesystem) == 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "fstatfs", path: temporary.path, errnoCode: errno)
        }
        let filesystemName = withUnsafeBytes(of: &filesystem.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        try XCTSkipUnless(filesystemName == "apfs", "此实测只接受 APFS 临时卷，当前：\(filesystemName)")
        root = temporary.appendingPathComponent("spaceguard-dedupe68-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
    }

    func cleanup() {
        // 只清除此测试方法创建的 UUID 私有临时目录，不接收调用方路径。
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ name: String, bytes: Data) throws -> URL {
        let file = try child(name)
        try bytes.write(to: file, options: .withoutOverwriting)
        return file
    }

    func link(_ name: String, to original: URL) throws -> URL {
        let file = try child(name)
        guard original.deletingLastPathComponent().path == root.path else {
            throw SpaceGuardError.invalidPath(path: original.path, reason: "仅允许本夹具文件")
        }
        try FileManager.default.linkItem(at: original, to: file)
        return file
    }

    func snapshot(_ file: URL) throws -> DedupeCandidateEntry {
        guard file.deletingLastPathComponent().path == root.path else {
            throw SpaceGuardError.invalidPath(path: file.path, reason: "仅允许本夹具文件")
        }
        var information = stat()
        guard lstat(file.path, &information) == 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "lstat", path: file.path, errnoCode: errno)
        }
        guard information.st_mode & S_IFMT == S_IFREG else {
            throw SpaceGuardError.invalidPath(path: file.path, reason: "夹具应为普通本地文件")
        }
        return DedupeCandidateEntry(
            identity: Self.identity(of: information), path: file.path, resolvedPath: file.path,
            entryType: .regularFile, logicalBytes: information.st_size, allocatedBytes: information.st_blocks * 512,
            permissionState: .accessible, datalessState: .local, modifiedAt: nil,
            linkCount: UInt64(information.st_nlink), cloneStatus: .unknown
        )
    }

    func run(_ entries: [DedupeCandidateEntry], reader: FixtureContentReader) async -> DedupePipelineReport {
        await DedupePipelineActor(
            contentReader: reader, denylist: HardcodedDenylist(homeDirectory: root.path + "/synthetic-home"),
            sampleByteCount: 4096, streamChunkSize: 2048
        ).runPipeline(entries: entries)
    }

    static func identity(of information: stat) -> FileIdentity {
        FileIdentity(volumeID: UInt64(UInt32(bitPattern: information.st_dev)), fileID: UInt64(information.st_ino))
    }

    private func child(_ name: String) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw SpaceGuardError.invalidPath(path: name, reason: "只允许单个夹具文件名")
        }
        return root.appendingPathComponent(name)
    }
}

/// 只供本测试读取事先登记的自建普通文件，不启用生产端默认停用的读取器。
private final class FixtureContentReader: DedupeContentReading, @unchecked Sendable {
    enum Phase: Hashable {
        case preHash, fullHash
    }

    private let entries: [String: DedupeCandidateEntry]
    private let lock = NSLock()
    private var paths: [Phase: [String]] = [:]

    init(entries: [DedupeCandidateEntry]) {
        self.entries = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
    }

    func trace(_ phase: Phase) -> [String] {
        lock.withLock { paths[phase, default: []] }
    }

    func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
        try withFixtureHandle(entry, phase: .preHash) { handle in
            let length = Int(entry.logicalBytes)
            let first = try readExactly(min(length, sampleByteCount), from: handle)
            guard length > sampleByteCount * 2 else {
                let rest = try readExactly(length - first.count, from: handle)
                return Self.hex(SHA256.hash(data: first + rest))
            }
            try handle.seek(toOffset: UInt64(length - sampleByteCount))
            let last = try readExactly(sampleByteCount, from: handle)
            return Self.hex(SHA256.hash(data: first + last))
        }
    }

    func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
        try withFixtureHandle(entry, phase: .fullHash) { handle in
            var remaining = Int(entry.logicalBytes)
            var hash = SHA256()
            while remaining > 0 {
                let batch = try readExactly(min(remaining, chunkSize), from: handle)
                hash.update(data: batch)
                remaining -= batch.count
            }
            return Self.hex(hash.finalize())
        }
    }

    static func hex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private func withFixtureHandle<T>(
        _ entry: DedupeCandidateEntry, phase: Phase, perform: (FileHandle) throws -> T
    ) throws -> T {
        lock.withLock { paths[phase, default: []].append(entry.path) }
        guard entries[entry.path] == entry, (1...16_384).contains(entry.logicalBytes) else {
            throw SpaceGuardError.invalidPath(path: entry.path, reason: "未登记的夹具")
        }
        let descriptor = Darwin.open(entry.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "open", path: entry.path, errnoCode: errno)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var information = stat()
        guard fstat(descriptor, &information) == 0,
              information.st_mode & S_IFMT == S_IFREG,
              APFSFixture.identity(of: information) == entry.identity,
              information.st_size == entry.logicalBytes else {
            throw SpaceGuardError.toctouMismatch(path: entry.path, reason: "夹具不再是登记的普通文件")
        }
        return try perform(handle)
    }

    private func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            data.append(chunk)
        }
        return data
    }
}
