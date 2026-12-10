import Darwin
import Foundation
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
