import CryptoKit
import Darwin
import Foundation
import SpaceGuardCore
import Testing
@testable import SpaceGuardDedupe

struct DescriptorDedupeContentReaderTests {
    @Test("显式授权的本地合成文件首尾与分块哈希和独立单次摘要一致，原偏移不变")
    func confirmedLocalDescriptorHash() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data((0..<180_123).map { index in UInt8(truncatingIfNeeded: index / 37 + index) })
        let file = try fixtureFile("ordinary.bin", in: directory, data: data)
        defer { _ = Darwin.close(file.fd) }
        let grant = try AuthorizedDedupeReadCapability(borrowingVerifiedDescriptor: file.fd, expected: file.entry)
        let reader = DescriptorDedupeContentReader { _ in grant }
        let originalOffset = Darwin.lseek(file.fd, 37, SEEK_SET)
        #expect(originalOffset == 37)
        let expectedFull = reference(data)
        let expectedSampling = reference(Data(data.prefix(4096)) + Data(data.suffix(4096)))
        #expect(try reader.readPreHash(entry: file.entry, sampleByteCount: 4096) == expectedSampling)
        #expect(try reader.readFullSHA256(entry: file.entry, chunkSize: 1024) == expectedFull)
        #expect(try reader.readFullSHA256(entry: file.entry, chunkSize: 65536) == expectedFull)
        #expect(Darwin.lseek(file.fd, 0, SEEK_CUR) == originalOffset)
        #expect(try Data(contentsOf: directory.appendingPathComponent("ordinary.bin")) == data)
    }

    @Test("协议注入进入原精确去重流水线；首尾一致但中间不同的普通文件不合并")
    func descriptorReaderRunsThroughExistingPipeline() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data(repeating: 0x57, count: 16_384)
        var different = data
        different[8192] = 0x86
        let first = try fixtureFile("first.bin", in: directory, data: data)
        defer { _ = Darwin.close(first.fd) }
        let second = try fixtureFile("second.bin", in: directory, data: data)
        defer { _ = Darwin.close(second.fd) }
        let third = try fixtureFile("third.bin", in: directory, data: different)
        defer { _ = Darwin.close(third.fd) }
        let files = [first, second, third]
        let capabilities = try Dictionary(uniqueKeysWithValues: files.map {
            ($0.entry.identity, try AuthorizedDedupeReadCapability(borrowingVerifiedDescriptor: $0.fd, expected: $0.entry))
        })
        let reader = DescriptorDedupeContentReader { capabilities[$0.identity] }
        let result = await DedupePipelineActor(contentReader: reader).runPipeline(entries: files.map(\.entry))
        #expect(result.stage3PreHashBucketCount == 1)
        #expect(result.groups.count == 1)
        #expect(result.groups.first?.sha256Hex == reference(data))
        let baseline = await DedupePipelineActor().runPipeline(entries: files.map(\.entry))
        #expect(baseline.groups.isEmpty)
    }

    @Test("短文件首尾不重复；能力拥有独立描述符生命周期")
    func shortFileOwnership() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try fixtureFile("short.bin", in: directory, data: Data("abc".utf8))
        let grant: AuthorizedDedupeReadCapability
        do {
            defer { _ = Darwin.close(file.fd) }
            grant = try AuthorizedDedupeReadCapability(borrowingVerifiedDescriptor: file.fd, expected: file.entry)
        }
        let reader = DescriptorDedupeContentReader { _ in grant }
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(try reader.readPreHash(entry: file.entry, sampleByteCount: 2) == expected)
        #expect(try reader.readFullSHA256(entry: file.entry, chunkSize: 1) == expected)
    }

    @Test("没有授权和取消都不读取文件；不完整或不同的期望事实仅在内存拒绝")
    func missingConsentAndUnverifiedFacts() async throws {
        let stamp = try #require(DedupeDescriptorEvidence.Stamp(timespec(tv_sec: 1_730_000_000, tv_nsec: 123)))
        let identity = FileIdentity(volumeID: 5, fileID: 8)
        let sample = DedupeDescriptorEvidence(
            identity: identity, bytes: 42, mode: mode_t(S_IFREG), flags: 0, links: 1, generation: 0,
            modified: stamp, changed: stamp
        )
        let entry = dryCandidate(identity: identity, bytes: 42, modified: stamp.date)
        #expect(sample.matches(entry))
        #expect(!sample.matches(dryCandidate(identity: identity, bytes: 0, modified: stamp.date)))
        #expect(!sample.matches(dryCandidate(identity: identity, bytes: 42, modified: nil)))
        #expect(!sample.matches(dryCandidate(identity: FileIdentity(volumeID: 5, fileID: 9), bytes: 42, modified: stamp.date)))

        let reader = DescriptorDedupeContentReader { _ in nil }
        #expect(throws: SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)) {
            try reader.readFullSHA256(entry: entry, chunkSize: 4096)
        }
        #expect(throws: SpaceGuardError.self) { try reader.readPreHash(entry: entry, sampleByteCount: Int.max) }
        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try reader.readFullSHA256(entry: entry, chunkSize: 1024)
                return false
            } catch { return (error as? SpaceGuardError) == .cancelled }
        }.value
        #expect(cancelled)
    }

    private func dryCandidate(identity: FileIdentity, bytes: Int64, modified: Date?) -> DedupeCandidateEntry {
        .init(identity: identity, path: "/private/tmp/sg-dedupe-memory-only.bin",
              resolvedPath: "/private/tmp/sg-dedupe-memory-only.bin", entryType: .regularFile,
              logicalBytes: bytes, allocatedBytes: 0, permissionState: .accessible,
              datalessState: .local, modifiedAt: modified, linkCount: 1)
    }

    private func fixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("spaceguard-descriptor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func fixtureFile(_ name: String, in directory: URL, data: Data) throws -> (entry: DedupeCandidateEntry, fd: Int32) {
        let path = directory.appendingPathComponent(name).path
        try data.write(to: URL(fileURLWithPath: path))
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw SpaceGuardError.systemCallFailed(operation: "open fixture", path: path, errnoCode: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            _ = Darwin.close(fd)
            throw SpaceGuardError.systemCallFailed(operation: "fstat fixture", path: path, errnoCode: code)
        }
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        return (
            .init(identity: .init(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino)),
                  path: path, resolvedPath: path, entryType: .regularFile, logicalBytes: info.st_size,
                  allocatedBytes: info.st_blocks * 512, permissionState: .accessible, datalessState: .local,
                  modifiedAt: modified, linkCount: UInt64(info.st_nlink)), fd
        )
    }

    private func reference(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
