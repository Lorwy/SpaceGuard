import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardStorage
import Testing
@testable import SpaceGuardScanner

struct SelectedDirectorySamplerTests {
    @Test("所选目录只读读出正常树，硬链接去重且不写账本")
    func readsSelectedTreeAndCountsHardLinksOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let nested = try fixture.directory("层级")
        let original = try fixture.file("原始.bin", byteCount: 64 * 1024)
        let alias = nested.appendingPathComponent("副本.bin")
        try FileManager.default.linkItem(at: original, to: alias)

        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        #expect(sampler.volumeUUID(for: fixture.root.path) == nil)
        let scanner = ScannerActor(sampler: sampler)
        let scan = try await scanner.scan(rootURL: fixture.root, storage: nil)

        #expect(scan.rootPath == fixture.root.path)
        #expect(scan.scanID == nil)
        #expect(scan.status == .completed)
        #expect(scan.coverageScope == .complete)
        #expect(scan.gaps.isEmpty)
        #expect(Set(scan.entries.map(\.node.path)) == Set([fixture.root.path, nested.path, original.path, alias.path]))
        let files = scan.entries.filter { $0.node.fileType == .regularFile }
        let physicalIdentity = try #require(files.first?.node.identity)
        let allocated = try #require(files.first?.node.size.allocatedBytes)
        #expect(files.count == 2)
        #expect(files.allSatisfy { $0.node.identity == physicalIdentity && $0.linkCount == 2 })
        #expect(physicalIdentity.volumeID == scan.rootVolumeID)
        #expect(allocated > 0)
        #expect(scan.hardLinkDuplicateCount == 1)
        #expect(scan.totalLogicalBytes == 128 * 1024)
        #expect(scan.deduplicatedAllocatedBytes == allocated)
        #expect(scan.estimatedReclaimableBytes == nil)
    }

    @Test("子目录先由已选父目录登记，再允许枚举")
    func admitsDirectoryOnlyAfterListingItsParent() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let nested = try fixture.directory("nested")
        let child = try fixture.file("leaf.bin", in: nested)
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let observed = Date()

        if case .success = sampler.listDirectory(at: nested.path, observedAt: observed) {
            Issue.record("未观察的子目录不应被枚举")
        }
        let root = try sampler.sampleMetadata(at: fixture.root.path, observedAt: observed).get()
        #expect(root.path == fixture.root.path)
        #expect(root.fileType == .directory)

        let rootChildren = try sampler.listDirectory(at: fixture.root.path, observedAt: observed).get()
        #expect(rootChildren.map(\.path) == [nested.path])
        #expect(rootChildren.first?.identity.volumeID == root.identity.volumeID)
        let entries = try sampler.listDirectory(at: nested.path, observedAt: observed).get()
        #expect(entries.map(\.path) == [child.path])
        #expect(entries.first?.fileType == .regularFile)
    }

    @Test("预先取消时不开始根采样")
    func preCancelledSamplerCallReportsCancellation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let task = Task {
            withUnsafeCurrentTask { task in task?.cancel() }
            return sampler.sampleMetadata(at: fixture.root.path, observedAt: Date())
        }
        switch await task.value {
        case let .failure(.systemCallFailed(_, _, errnoCode)):
            #expect(errnoCode == ECANCELED)
        default:
            Issue.record("预先取消未报告 ECANCELED")
        }
    }

    @Test("观察预算用尽时保留已知路径，但覆盖范围不完整")
    func reportsPartialCoverageWhenEntryBudgetIsExhausted() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let nested = try fixture.directory("nested")
        let children = try (1...4).map { try fixture.file("leaf-\($0).bin", in: nested) }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root, maximumEntries: 2)
        let scanner = ScannerActor(sampler: sampler)

        let scan = try await scanner.scan(rootURL: fixture.root, storage: nil)
        let observedPaths = Set(scan.entries.map(\.node.path))
        #expect(observedPaths.contains(fixture.root.path))
        #expect(observedPaths.contains(nested.path))
        #expect(observedPaths.isDisjoint(with: children.map(\.path)))
        #expect(scan.status == .completed)
        #expect(scan.coverageScope == .partialWithGaps)
        #expect(!scan.isBaselineSnapshotEligible)
        #expect(scan.snapshots.isEmpty)
        #expect(scan.gaps.contains { $0.path == nested.path && $0.kind == .ioError })
    }

    @Test("在正常目录间响应取消，未扫叶子不进入结果")
    func cancellationAtProgressCheckpointStopsBeforeNextDirectory() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let nested = try fixture.directory("nested")
        let leaf = try fixture.file("leaf.bin", in: nested)
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let scanner = ScannerActor(sampler: sampler)
        let task = Task {
            try await scanner.scan(
                rootURL: fixture.root, configuration: ScanConfiguration(yieldIntervalDirectories: 1), storage: nil
            ) { progress in
                if progress.currentPath == fixture.root.path {
                    withUnsafeCurrentTask { task in task?.cancel() }
                }
            }
        }
        let scan = try await task.value
        #expect(scan.status == .cancelled)
        #expect(scan.coverageScope == .partialCancelled)
        #expect(scan.coverageReasons.contains(.cancelled))
        #expect(!scan.entries.contains { $0.node.path == leaf.path })
    }

    @Test("显式历史身份在普通本地目录句柄上读取同卷 UUID，默认地图保持未知")
    func historyVolumeIdentityUsesSelectedDescriptors() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.directory("history-one")
        let second = try fixture.directory("history-two")
        let left = try SelectedDirectorySampler(selectedDirectoryURL: first)
        let right = try SelectedDirectorySampler(selectedDirectoryURL: second)

        // 仅对本测试刚创建、稳定不改名的目录用 Foundation 作独立卷属性对照。
        let expectedText = try #require(try first.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let expected = try #require(UUID(uuidString: expectedText))
        var mount = statfs()
        _ = try #require(statfs(first.path, &mount) == 0)
        #expect(mount.f_flags & UInt32(MNT_LOCAL) != 0)
        let filesystem = withUnsafeBytes(of: mount.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let leftScope = try #require(left.historyVolumeIdentity())
        let rightScope = try #require(right.historyVolumeIdentity())

        #expect(leftScope.rootPath.utf8.elementsEqual(first.path.utf8))
        #expect(rightScope.rootPath.utf8.elementsEqual(second.path.utf8))
        #expect(leftScope.rootIdentity == (try left.sampleMetadata(at: first.path, observedAt: Date()).get().identity))
        #expect(rightScope.rootIdentity == (try right.sampleMetadata(at: second.path, observedAt: Date()).get().identity))
        #expect(leftScope.rootIdentity.volumeID == rightScope.rootIdentity.volumeID)
        #expect(leftScope.rootIdentity.fileID != rightScope.rootIdentity.fileID)
        #expect(leftScope.volumeUUID == expected && rightScope.volumeUUID == expected)
        print("[selected-history-volume] fixture_filesystem=\(filesystem) independent_uuid_match=\(leftScope.volumeUUID == expected && rightScope.volumeUUID == expected)")
        #expect(left.historyVolumeIdentity() == leftScope)
        #expect(left.volumeUUID(for: first.path) == nil && right.volumeUUID(for: second.path) == nil)
    }

    @Test("缺卷属性、短返回、系统无 UUID 均不生成历史卷身份")
    func historyVolumeReplyRejectsUnknownAndIncompleteRecords() throws {
        let expected = try #require(UUID(uuidString: "caa26f94-dc9d-447f-af83-12239d476cae"))
        let valid = volumeReply(uuid: expected.uuid, mask: UInt32(ATTR_VOL_UUID))
        #expect(valid.withUnsafeBytes { SelectedDirectorySampler.decodeHistoryVolumeUUID($0) } == expected)

        let nothing = [UInt8]()
        let incomplete = Array(valid.dropLast())
        let absent = volumeReply(uuid: expected.uuid, mask: 0)
        let zero = volumeReply(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), mask: UInt32(ATTR_VOL_UUID))
        let shortReported = volumeReply(uuid: expected.uuid, mask: UInt32(ATTR_VOL_UUID), reportedLength: 4)
        for record in [nothing, incomplete, absent, zero, shortReported] {
            #expect(record.withUnsafeBytes { SelectedDirectorySampler.decodeHistoryVolumeUUID($0) } == nil)
        }
    }

    @Test("已取消的显式请求不生成已验证卷身份")
    func preCancelledHistoryVolumeIdentityStaysUnknown() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return sampler.historyVolumeIdentity()
        }
        #expect(await task.value == nil)
    }

    @Test("选定根路径标签依字节区别，不能用 Swift 等价拼写混同历史范围")
    func historyVolumeIdentityKeepsOriginalRootSpelling() {
        let identity = FileIdentity(volumeID: 1, fileID: 2)
        let uuid = UUID()
        let a = SelectedDirectoryVolumeIdentity(rootPath: "/fixture/caf\u{00E9}", rootIdentity: identity, volumeUUID: uuid)
        let b = SelectedDirectoryVolumeIdentity(rootPath: "/fixture/cafe\u{0301}", rootIdentity: identity, volumeUUID: uuid)
        #expect(a.rootPath == b.rootPath)
        #expect(a != b)
    }

    @Test("真实所选目录扫描登记深层普通文件，只在受信同步处理期间借用只读同一对象")
    func selectedContentBorrowReadsOnlyObservedOrdinaryFixture() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let folder = try fixture.directory("nested")
        let file = try fixture.file("observed.bin", in: folder)
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root, enableContentObservation: true)
        let scanner = ScannerActor(sampler: sampler)
        let output = try await scanner.scan(rootURL: fixture.root, storage: nil)
        let observed = try #require(output.entries.first { $0.node.path == file.path })
        #expect(output.status == .completed)
        #expect(output.scanID == nil)
        let permit = try #require(sampler.contentReadPermit(for: observed))
        let bytes = try sampler.withObservedRegularFileDescriptor(permit) { fd in
            let flags = fcntl(fd, F_GETFL)
            #expect(flags >= 0 && flags & O_ACCMODE == O_RDONLY)
            let descriptorFlags = fcntl(fd, F_GETFD)
            #expect(descriptorFlags >= 0 && descriptorFlags & FD_CLOEXEC != 0)
            var data = [UInt8](repeating: 0, count: 64)
            let amount = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
            #expect(amount == 64)
            return data
        }
        #expect(bytes == Array(repeating: 0x4A, count: 64))
    }

    @Test("无已观察事实、普通元数据默认模式及已结束会话均不签发读取凭据")
    func selectedContentRequiresOptInAndCurrentObservations() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let file = try fixture.file("fixture.bin")
        let defaultSampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let ordinary = try await ScannerActor(sampler: defaultSampler).scan(rootURL: fixture.root, storage: nil)
        let entry = try #require(ordinary.entries.first { $0.node.path == file.path })
        #expect(defaultSampler.contentReadPermit(for: entry) == nil)
        let selected = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root, enableContentObservation: true)
        #expect(selected.contentReadPermit(for: entry) == nil)
        let scan = try await ScannerActor(sampler: selected).scan(rootURL: fixture.root, storage: nil)
        let currentEntry = try #require(scan.entries.first { $0.node.path == file.path })
        let rootEntry = try #require(scan.entries.first { $0.node.path == fixture.root.path })
        #expect(selected.contentReadPermit(for: rootEntry) == nil)
        let permit = try #require(selected.contentReadPermit(for: currentEntry))
        selected.endContentObservation()
        #expect(selected.contentReadPermit(for: currentEntry) == nil)
        #expect(throws: SpaceGuardError.self) {
            try selected.withObservedRegularFileDescriptor(permit) { _ in Issue.record("会话结束后不应调用处理") }
        }
    }

    @Test("短期许可到期或任务已取消都不调用借用闭包")
    func selectedContentTimeoutAndCancellationDoNotRead() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let file = try fixture.file("fixture.bin")
        let localClock = ContentTestClock()
        let sampler = try SelectedDirectorySampler(
            selectedDirectoryURL: fixture.root, maximumEntries: 100,
            enableContentObservation: true, contentNow: { localClock.instant() }
        )
        let scan = try await ScannerActor(sampler: sampler).scan(rootURL: fixture.root, storage: nil)
        let entry = try #require(scan.entries.first { $0.node.path == file.path })
        let expiring = try #require(sampler.contentReadPermit(for: entry))
        localClock.advance(.seconds(60))
        #expect(throws: SpaceGuardError.self) {
            try sampler.withObservedRegularFileDescriptor(expiring) { _ in Issue.record("到期后不应调用处理") }
        }

        let current = try #require(sampler.contentReadPermit(for: entry))
        let cancellation = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try sampler.withObservedRegularFileDescriptor(current) { _ in Issue.record("任务取消后不应调用处理") }
                return false
            } catch let error as SpaceGuardError {
                if case let .systemCallFailed(_, _, code) = error { return code == ECANCELED }
                return false
            } catch { return false }
        }.value
        #expect(cancellation)
    }

    private final class ContentTestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now = ContinuousClock.now

        func instant() -> ContinuousClock.Instant { lock.withLock { now } }
        func advance(_ duration: Duration) { lock.withLock { now = now.advanced(by: duration) } }
    }

    private func volumeReply(uuid: uuid_t, mask: UInt32, reportedLength: UInt32? = nil) -> [UInt8] {
        let size = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size + MemoryLayout<uuid_t>.size
        var length = reportedLength ?? UInt32(size)
        var returned = attribute_set_t()
        returned.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        returned.volattr = mask
        var payload = uuid
        return withUnsafeBytes(of: &length) { Array($0) }
            + withUnsafeBytes(of: &returned) { Array($0) }
            + withUnsafeBytes(of: &payload) { Array($0) }
    }

    private struct Fixture {
        let root: URL

        init() throws {
            let temporary = FileManager.default.temporaryDirectory.path
            let parentPath = try #require(realpath(temporary, nil))
            defer { free(parentPath) }
            let parent = URL(fileURLWithPath: String(cString: parentPath), isDirectory: true)
            root = parent.appendingPathComponent("spaceguard-selected-scan-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }

        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }

        func file(_ name: String, in directory: URL? = nil, byteCount: Int = 4096) throws -> URL {
            let url = (directory ?? root).appendingPathComponent(name)
            try Data(repeating: 0x4A, count: byteCount).write(to: url, options: .withoutOverwriting)
            return url
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
