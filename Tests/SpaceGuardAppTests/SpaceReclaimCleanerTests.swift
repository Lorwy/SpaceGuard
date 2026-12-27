import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardScanner
import XCTest

final class SpaceReclaimCleanerTests: XCTestCase {
    private final class MockTrashMover: AppTrashMoving, @unchecked Sendable {
        let trashDir: URL
        private let lock = NSLock()
        private(set) var movedPaths: [String] = []

        init(trashDir: URL) {
            self.trashDir = trashDir
        }

        func moveToTrash(at url: URL) throws -> URL {
            let dest = trashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: dest)
            lock.lock()
            movedPaths.append(url.path)
            lock.unlock()
            return dest
        }
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeBytes(_ count: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x2B, count: count).write(to: url)
    }

    private func identity(at path: String) throws -> FileIdentity {
        var st = stat()
        XCTAssertEqual(Darwin.lstat(path, &st), 0)
        return FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
            fileID: UInt64(st.st_ino)
        )
    }

    private func snapshot(for url: URL, bytes: Int64) throws -> DirectFileSnapshot {
        var st = stat()
        XCTAssertEqual(Darwin.lstat(url.path, &st), 0)
        return DirectFileSnapshot(
            name: url.lastPathComponent,
            path: url.path,
            identity: FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
                fileID: UInt64(st.st_ino)
            ),
            allocatedBytes: bytes,
            logicalBytes: Int64(st.st_size),
            modifiedStamp: FileModificationStamp(
                seconds: st.st_mtimespec.tv_sec,
                nanoseconds: st.st_mtimespec.tv_nsec
            )
        )
    }

    func testCleanerPreservesSubdirectoriesProtectedUserFoldersAndGuardsTOCTOURace() throws {
        let sandbox = try makeTempDir("SG-ReclaimClean")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        let trashMover = MockTrashMover(trashDir: mockTrash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: fakeHome, trashMover: trashMover)

        // 用例 A：含子目录的密集目录 -> 仅清已确认直属普通文件，保留子目录和父目录本身
        let mixedDir = fakeHome.appendingPathComponent("Work/Mixed", isDirectory: true)
        let mixedFile1 = mixedDir.appendingPathComponent("a.bin")
        let mixedFile2 = mixedDir.appendingPathComponent("b.bin")
        let keepSubFile = mixedDir.appendingPathComponent("KeepSub/important.txt")
        try writeBytes(16_384, to: mixedFile1)
        try writeBytes(16_384, to: mixedFile2)
        try writeBytes(8_192, to: keepSubFile)

        let mixedItem = FileHeavyDirectoryItem(
            id: mixedDir.path,
            name: "Mixed",
            path: mixedDir.path,
            identity: try identity(at: mixedDir.path),
            directFileBytes: 32_768,
            directFileCount: 2,
            subdirectoryCount: 1,
            totalSubtreeBytes: 40_960,
            directFileRatio: 0.8,
            modifiedAt: nil,
            directFiles: [
                try snapshot(for: mixedFile1, bytes: 16_384),
                try snapshot(for: mixedFile2, bytes: 16_384)
            ]
        )
        XCTAssertEqual(cleaner.cleanMode(for: mixedItem), .directFilesOnly)

        // 用例 B：标准用户顶层容器 ~/Downloads（即便没有子目录也绝不能整目录移入废纸篓）
        let downloadsDir = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let dlFile1 = downloadsDir.appendingPathComponent("pkg1.bin")
        let dlFile2 = downloadsDir.appendingPathComponent("pkg2.bin")
        try writeBytes(16_384, to: dlFile1)
        try writeBytes(16_384, to: dlFile2)

        let downloadsItem = FileHeavyDirectoryItem(
            id: downloadsDir.path,
            name: "Downloads",
            path: downloadsDir.path,
            identity: try identity(at: downloadsDir.path),
            directFileBytes: 32_768,
            directFileCount: 2,
            subdirectoryCount: 0,
            totalSubtreeBytes: 32_768,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [
                try snapshot(for: dlFile1, bytes: 16_384),
                try snapshot(for: dlFile2, bytes: 16_384)
            ]
        )
        XCTAssertTrue(SpaceReclaimCleaner.isProtectedContainerFolder(path: downloadsDir.path, homeDirectory: fakeHome))
        XCTAssertEqual(cleaner.cleanMode(for: downloadsItem), .directFilesOnly)

        // 用例 C：普通纯叶目录 -> 同样统一只按冻结清单逐项移走直属文件，目录本身安全保留（零整目录 TOCTOU 窗口）
        let leafDir = fakeHome.appendingPathComponent("Exports/OldFrames", isDirectory: true)
        let leafF1 = leafDir.appendingPathComponent("f1.png")
        let leafF2 = leafDir.appendingPathComponent("f2.png")
        try writeBytes(16_384, to: leafF1)
        try writeBytes(16_384, to: leafF2)

        let leafItem = FileHeavyDirectoryItem(
            id: leafDir.path,
            name: "OldFrames",
            path: leafDir.path,
            identity: try identity(at: leafDir.path),
            directFileBytes: 32_768,
            directFileCount: 2,
            subdirectoryCount: 0,
            totalSubtreeBytes: 32_768,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [
                try snapshot(for: leafF1, bytes: 16_384),
                try snapshot(for: leafF2, bytes: 16_384)
            ]
        )
        XCTAssertEqual(cleaner.cleanMode(for: leafItem), .directFilesOnly)

        // 用例 D：TOCTOU 竞态防护 —— 扫描时是纯叶目录，清理前并发出现新子目录，必须自动降级为仅清已确认直属文件
        let raceDir = fakeHome.appendingPathComponent("Exports/RaceLeaf", isDirectory: true)
        let raceDirectFile = raceDir.appendingPathComponent("old.bin")
        try writeBytes(16_384, to: raceDirectFile)
        let raceItem = FileHeavyDirectoryItem(
            id: raceDir.path,
            name: "RaceLeaf",
            path: raceDir.path,
            identity: try identity(at: raceDir.path),
            directFileBytes: 16_384,
            directFileCount: 1,
            subdirectoryCount: 0,
            totalSubtreeBytes: 16_384,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [try snapshot(for: raceDirectFile, bytes: 16_384)]
        )
        let lateSubFile = raceDir.appendingPathComponent("LateCreatedSub/fresh.txt")
        try writeBytes(4_096, to: lateSubFile)

        // 用例 E：Denylist 保护的 ~/.ssh 必须阻断
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        let sshKey = sshDir.appendingPathComponent("id_ed25519")
        try writeBytes(4_096, to: sshKey)
        let deniedCandidate = ReclaimCandidateItem(
            id: sshDir.path,
            category: .appCaches,
            safety: .reviewRequired,
            displayName: ".ssh",
            path: sshDir.path,
            reason: "test",
            identity: try identity(at: sshDir.path),
            isDirectory: true,
            allocatedBytes: 4_096,
            modifiedAt: nil
        )

        let report = cleaner.remove(
            reclaimItems: [deniedCandidate],
            largeFiles: [],
            heavyDirectories: [mixedItem, downloadsItem, leafItem, raceItem]
        )

        XCTAssertEqual(report.movedCount, 4)
        XCTAssertEqual(report.failedCount, 1)

        // 验证 Mixed：已确认直属文件已移走，父目录和子目录完好保留
        XCTAssertFalse(FileManager.default.fileExists(atPath: mixedFile1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mixedFile2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepSubFile.path))

        // 验证 ~/Downloads：直属文件已移走，Downloads 目录自身完好保留
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadsDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dlFile1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dlFile2.path))

        // 验证纯叶目录 OldFrames：冻结直属文件已移走，目录本身安全保留（无整目录 TOCTOU 风险）
        XCTAssertTrue(FileManager.default.fileExists(atPath: leafDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leafF1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leafF2.path))

        // 验证 TOCTOU 降级：RaceLeaf 旧直属文件已移走，后建子目录完好保留
        XCTAssertFalse(FileManager.default.fileExists(atPath: raceDirectFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lateSubFile.path))

        // 验证 ~/.ssh 完好未动
        XCTAssertTrue(FileManager.default.fileExists(atPath: sshKey.path))
    }

    /// P0-1 回归测试：扫描后、执行前新写入的直属文件与被替换（inode 变更）的文件绝不被误删。
    func testCleanerStrictlyRespectsConfirmedManifestAndNeverDeletesLateAddedOrReplacedFiles() throws {
        let sandbox = try makeTempDir("SG-ReclaimManifest")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        let trashMover = MockTrashMover(trashDir: mockTrash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: fakeHome, trashMover: trashMover)

        // 场景 1：原本可整目录删除的纯叶目录，在扫描确认后新写入一个直属文件 -> 自动降级，目录与新文件完好保留
        let leafDir = fakeHome.appendingPathComponent("Exports/LeafWithLateFile", isDirectory: true)
        let confirmedOld = leafDir.appendingPathComponent("old-confirmed.bin")
        let replacedTarget = leafDir.appendingPathComponent("replaced.bin")
        try writeBytes(16_384, to: confirmedOld)
        try writeBytes(16_384, to: replacedTarget)

        let leafItem = FileHeavyDirectoryItem(
            id: leafDir.path,
            name: "LeafWithLateFile",
            path: leafDir.path,
            identity: try identity(at: leafDir.path),
            directFileBytes: 32_768,
            directFileCount: 2,
            subdirectoryCount: 0,
            totalSubtreeBytes: 32_768,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [
                try snapshot(for: confirmedOld, bytes: 16_384),
                try snapshot(for: replacedTarget, bytes: 16_384)
            ]
        )
        XCTAssertEqual(cleaner.cleanMode(for: leafItem), .directFilesOnly)

        // 模拟扫描确认之后：1) 写入全新文件；2) 原 replaced.bin 被删并重新创建一个不同 inode 的同名文件
        let lateAddedFile = leafDir.appendingPathComponent("brand-new-unsaved.txt")
        try writeBytes(4_096, to: lateAddedFile)
        try FileManager.default.removeItem(at: replacedTarget)
        try writeBytes(8_192, to: replacedTarget)

        // 场景 2：标准 ~/Downloads 目录在确认后新增下载文件 -> 仅移除旧确认文件，保留新下载文件
        let downloadsDir = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let oldDownload = downloadsDir.appendingPathComponent("old.dmg")
        try writeBytes(16_384, to: oldDownload)
        let downloadsItem = FileHeavyDirectoryItem(
            id: downloadsDir.path,
            name: "Downloads",
            path: downloadsDir.path,
            identity: try identity(at: downloadsDir.path),
            directFileBytes: 16_384,
            directFileCount: 1,
            subdirectoryCount: 0,
            totalSubtreeBytes: 16_384,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [try snapshot(for: oldDownload, bytes: 16_384)]
        )
        let lateDownload = downloadsDir.appendingPathComponent("just-downloaded.pdf")
        try writeBytes(4_096, to: lateDownload)

        // 场景 3：缺少冻结清单的大目录 -> 直接拒绝，绝不现扫现删
        let unfrozenDir = fakeHome.appendingPathComponent("Exports/Unfrozen", isDirectory: true)
        let unfrozenFile = unfrozenDir.appendingPathComponent("keep.bin")
        try writeBytes(8_192, to: unfrozenFile)
        let unfrozenItem = FileHeavyDirectoryItem(
            id: unfrozenDir.path,
            name: "Unfrozen",
            path: unfrozenDir.path,
            identity: try identity(at: unfrozenDir.path),
            directFileBytes: 8_192,
            directFileCount: 1,
            subdirectoryCount: 0,
            totalSubtreeBytes: 8_192,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: []
        )

        let report = cleaner.remove(
            reclaimItems: [],
            largeFiles: [],
            heavyDirectories: [leafItem, downloadsItem, unfrozenItem]
        )

        // 场景 1 有 1 个已确认文件成功移走、1 个已替换文件跳过 -> 严格记为 partialSuccess 而非完全成功；
        // 场景 2 全部已确认文件移走 -> succeeded；场景 3 缺少冻结清单 -> failed。
        XCTAssertEqual(report.movedCount, 1)
        XCTAssertEqual(report.partialCount, 1)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertFalse(report.isAllSucceeded)
        XCTAssertEqual(report.results.first?.status, .partialSuccess(movedCount: 1, skippedOrFailedCount: 1))
        XCTAssertEqual(report.results.last?.message.key, "reclaim.error.unfrozen_manifest")

        // 场景 1 断言：已确认旧文件移走；目录、后建新文件、以及 inode 已变的同名新文件全部完好保留
        XCTAssertFalse(FileManager.default.fileExists(atPath: confirmedOld.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: leafDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lateAddedFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacedTarget.path))

        // 场景 2 断言：旧下载已移走，后建新下载完好保留
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDownload.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lateDownload.path))

        // 场景 3 断言：未冻结清单目录完好未动
        XCTAssertTrue(FileManager.default.fileExists(atPath: unfrozenFile.path))
    }

    /// P0-2 回归测试：拦截父目录符号链接逃逸，且取消状态下枚举绝不允许放行整目录删除。
    func testCleanerBlocksParentSymlinkEscapeAndCancelledInspection() async throws {
        let sandbox = try makeTempDir("SG-ReclaimParentEscape")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        let sshKey = sshDir.appendingPathComponent("id_ed25519")
        try writeBytes(4_096, to: sshKey)
        let sshKeyID = try identity(at: sshKey.path)

        let fakeParent = fakeHome.appendingPathComponent("Work/SymlinkParent")
        try FileManager.default.createDirectory(at: fakeParent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fakeParent, withDestinationURL: sshDir)

        let escapedPath = fakeParent.appendingPathComponent("id_ed25519").path
        let escapedFile = LargeFileItem(
            id: escapedPath,
            name: "id_ed25519",
            path: escapedPath,
            parentDirectory: fakeParent.path,
            fileExtension: "",
            identity: sshKeyID,
            allocatedBytes: 4_096,
            modifiedAt: nil
        )

        let trashMover = MockTrashMover(trashDir: mockTrash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: fakeHome, trashMover: trashMover)
        let report = cleaner.remove(reclaimItems: [], largeFiles: [escapedFile], heavyDirectories: [])

        XCTAssertEqual(report.movedCount, 0)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertEqual(report.results.first?.message.key, "cleaner.error.parent_symlink_blocked")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sshKey.path), "父目录符号链接逃逸绝不能删除目标文件")

        // 验证取消状态下清理大目录不会移走任何文件
        let normalDir = fakeHome.appendingPathComponent("Exports/CancelCheck", isDirectory: true)
        let normalFile = normalDir.appendingPathComponent("a.bin")
        try writeBytes(4_096, to: normalFile)
        let snap = try snapshot(for: normalFile, bytes: 4_096)
        let cancelItem = FileHeavyDirectoryItem(
            id: normalDir.path,
            name: "CancelCheck",
            path: normalDir.path,
            identity: try identity(at: normalDir.path),
            directFileBytes: 4_096,
            directFileCount: 1,
            subdirectoryCount: 0,
            totalSubtreeBytes: 4_096,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [snap]
        )

        let cancelledTask = Task { () -> SpaceReclaimRemovalReport in
            withUnsafeCurrentTask { $0?.cancel() }
            return cleaner.remove(reclaimItems: [], largeFiles: [], heavyDirectories: [cancelItem])
        }
        let cancelledReport = await cancelledTask.value
        XCTAssertEqual(cancelledReport.movedCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: normalFile.path))
    }

    /// P1-2 回归测试：当 A 目录清理成功但 B 目录清理失败时，绝不能把 B 底下未被移除的大文件判定为已移除。
    func testPartialSuccessReportDoesNotMarkLargeFilesUnderFailedDirectoryAsRemoved() throws {
        let sandbox = try makeTempDir("SG-ReclaimPartial")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        // 目录 A（合法且可清理）及其内部大文件
        let okDir = fakeHome.appendingPathComponent("Library/Caches/OkCache", isDirectory: true)
        let okBlob = okDir.appendingPathComponent("ok.blob")
        try writeBytes(32_768, to: okBlob)
        let okReclaim = ReclaimCandidateItem(
            id: okDir.path,
            category: .appCaches,
            safety: .safeRecommended,
            displayName: "OkCache",
            path: okDir.path,
            reason: "cache",
            identity: try identity(at: okDir.path),
            isDirectory: true,
            allocatedBytes: 32_768,
            modifiedAt: nil,
            frozenEntries: [try snapshot(for: okBlob, bytes: 32_768)]
        )
        let okLarge = LargeFileItem(
            id: okBlob.path,
            name: "ok.blob",
            path: okBlob.path,
            parentDirectory: okDir.path,
            fileExtension: "blob",
            identity: try identity(at: okBlob.path),
            allocatedBytes: 32_768,
            modifiedAt: nil
        )

        // 目录 B（故意传入过期 identity 导致清理失败）及其内部大文件
        let failDir = fakeHome.appendingPathComponent("Library/Caches/FailCache", isDirectory: true)
        let failBlob = failDir.appendingPathComponent("keep-still-there.blob")
        try writeBytes(32_768, to: failBlob)
        let failReclaim = ReclaimCandidateItem(
            id: failDir.path,
            category: .appCaches,
            safety: .safeRecommended,
            displayName: "FailCache",
            path: failDir.path,
            reason: "cache",
            identity: FileIdentity(volumeID: 999, fileID: 999_999),
            isDirectory: true,
            allocatedBytes: 32_768,
            modifiedAt: nil,
            frozenEntries: [try snapshot(for: failBlob, bytes: 32_768)]
        )
        let failLarge = LargeFileItem(
            id: failBlob.path,
            name: "keep-still-there.blob",
            path: failBlob.path,
            parentDirectory: failDir.path,
            fileExtension: "blob",
            identity: try identity(at: failBlob.path),
            allocatedBytes: 32_768,
            modifiedAt: nil
        )

        let trashMover = MockTrashMover(trashDir: mockTrash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: fakeHome, trashMover: trashMover)
        let report = cleaner.remove(
            reclaimItems: [okReclaim, failReclaim],
            largeFiles: [okLarge, failLarge],
            heavyDirectories: []
        )

        XCTAssertEqual(report.movedCount, 1)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertTrue(report.didRemove(largeFile: okLarge, denylist: cleaner.denylist))
        XCTAssertFalse(report.didRemove(largeFile: failLarge, denylist: cleaner.denylist), "失败目录底下的大文件仍存在磁盘上，绝不能被 UI 隐藏")
        XCTAssertTrue(FileManager.default.fileExists(atPath: failBlob.path))
    }

    /// P1-4 回归测试：同时勾选目录与其内部大文件时不重复计数、不重复移动。
    func testDeduplicatedSelectionPreventsDoubleCountingAndDoubleRemoval() throws {
        let sandbox = try makeTempDir("SG-ReclaimDedup")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        // 1. 分类目录及其内部大文件同时被勾选
        let cacheDir = fakeHome.appendingPathComponent("Library/Caches/HeavyCache", isDirectory: true)
        let cacheBlob = cacheDir.appendingPathComponent("huge.blob")
        try writeBytes(65_536, to: cacheBlob)

        let reclaimDir = ReclaimCandidateItem(
            id: cacheDir.path,
            category: .appCaches,
            safety: .safeRecommended,
            displayName: "HeavyCache",
            path: cacheDir.path,
            reason: "cache",
            identity: try identity(at: cacheDir.path),
            isDirectory: true,
            allocatedBytes: 65_536,
            modifiedAt: nil,
            frozenEntries: [try snapshot(for: cacheBlob, bytes: 65_536)]
        )
        let nestedLarge = LargeFileItem(
            id: cacheBlob.path,
            name: "huge.blob",
            path: cacheBlob.path,
            parentDirectory: cacheDir.path,
            fileExtension: "blob",
            identity: try identity(at: cacheBlob.path),
            allocatedBytes: 65_536,
            modifiedAt: nil
        )

        // 2. 大目录（仅清直属文件）及其直属大文件同时被勾选
        let downloadsDir = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let bigIso = downloadsDir.appendingPathComponent("os.iso")
        let otherZip = downloadsDir.appendingPathComponent("other.zip")
        try writeBytes(65_536, to: bigIso)
        try writeBytes(16_384, to: otherZip)

        let downloadsHeavy = FileHeavyDirectoryItem(
            id: downloadsDir.path,
            name: "Downloads",
            path: downloadsDir.path,
            identity: try identity(at: downloadsDir.path),
            directFileBytes: 81_920,
            directFileCount: 2,
            subdirectoryCount: 0,
            totalSubtreeBytes: 81_920,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [
                try snapshot(for: bigIso, bytes: 65_536),
                try snapshot(for: otherZip, bytes: 16_384)
            ]
        )
        let downloadsLarge = LargeFileItem(
            id: bigIso.path,
            name: "os.iso",
            path: bigIso.path,
            parentDirectory: downloadsDir.path,
            fileExtension: "iso",
            identity: try identity(at: bigIso.path),
            allocatedBytes: 65_536,
            modifiedAt: nil
        )

        let trashMover = MockTrashMover(trashDir: mockTrash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: fakeHome, trashMover: trashMover)

        let dedup = cleaner.deduplicatedSelection(
            reclaimItems: [reclaimDir],
            largeFiles: [nestedLarge, downloadsLarge],
            heavyDirectories: [downloadsHeavy]
        )
        XCTAssertEqual(dedup.reclaimItems.count, 1)
        XCTAssertEqual(dedup.heavyDirectories.count, 1)
        XCTAssertEqual(dedup.largeFiles.count, 0, "已被已选目录覆盖的两个大文件不应重复计数")
        XCTAssertEqual(dedup.omittedDuplicateCount, 2)
        XCTAssertEqual(dedup.estimatedTrashBytes, 65_536 + 81_920)

        let report = cleaner.remove(
            reclaimItems: [reclaimDir],
            largeFiles: [nestedLarge, downloadsLarge],
            heavyDirectories: [downloadsHeavy]
        )
        XCTAssertEqual(report.movedCount, 2)
        XCTAssertEqual(report.failedCount, 0, "去重后不应出现第二次删除报错")
        XCTAssertEqual(report.movedToTrashBytes, 65_536 + 81_920)
    }

    /// P0-3 回归测试：临时目录取消默认勾选、扫描后新增文件不被带走、普通文件原地修改（大小/时间变化）被精确拦截。
    func testTempDirNotRecommendedAndLateAddedOrInPlaceModifiedFilesArePreserved() throws {
        let sandbox = try makeTempDir("SG-ReclaimP03")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let fakeTemp = sandbox.appendingPathComponent("Temp", isDirectory: true)
        let workDir = fakeTemp.appendingPathComponent("Work", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        let existingBuild = workDir.appendingPathComponent("build.bin")
        try Data(repeating: 1, count: 2 * 1024 * 1024).write(to: existingBuild)

        let scanner = SpaceReclaimScanner(homeDirectory: fakeHome, temporaryDirectory: fakeTemp)
        let items = scanner.scanCategorizedReclaimables()
        let tempWorkItem = try XCTUnwrap(items.first(where: { $0.path == workDir.path }))
        XCTAssertEqual(tempWorkItem.safety, .reviewRequired, "临时目录绝不允许默认勾选为 safeRecommended")

        // 扫描完成后，在该临时目录中新增一个文件
        let lateFresh = workDir.appendingPathComponent("new.txt")
        try Data([2, 3, 4]).write(to: lateFresh)

        // 同时构造一个普通大文件，扫描后原地覆写使其逻辑大小翻倍（inode 不变）
        let mutableFile = fakeHome.appendingPathComponent("mutable.bin")
        try Data(repeating: 1, count: 8_192).write(to: mutableFile)
        var stBefore = stat()
        XCTAssertEqual(Darwin.lstat(mutableFile.path, &stBefore), 0)
        let largeItem = LargeFileItem(
            id: mutableFile.path,
            name: "mutable.bin",
            path: mutableFile.path,
            parentDirectory: fakeHome.path,
            fileExtension: "bin",
            identity: try identity(at: mutableFile.path),
            allocatedBytes: 8_192,
            logicalBytes: Int64(stBefore.st_size),
            modifiedAt: Date(timeIntervalSince1970: Double(stBefore.st_mtimespec.tv_sec)),
            modifiedStamp: FileModificationStamp(
                seconds: stBefore.st_mtimespec.tv_sec,
                nanoseconds: stBefore.st_mtimespec.tv_nsec
            )
        )
        let handle = try FileHandle(forWritingTo: mutableFile)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(repeating: 9, count: 16_384))
        try handle.close()

        let cleaner = SpaceReclaimCleaner(
            homeDirectory: fakeHome,
            trashMover: MockTrashMover(trashDir: mockTrash)
        )
        let report = cleaner.remove(
            reclaimItems: [tempWorkItem],
            largeFiles: [largeItem],
            heavyDirectories: []
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: existingBuild.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lateFresh.path), "扫描后新增的临时目录文件绝不能被一起移走")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mutableFile.path), "扫描后原地修改的普通文件绝不能被静默移走")
        XCTAssertEqual(report.results.last?.message.key, "cleaner.error.file_modified_since_scan")
    }

    /// 回归测试：冻结分类目录与内部重叠大目录共用同一 4096B 文件时，全局规划只计 4096B 且只移动一次；
    /// 同时覆盖嵌套分类目录、未选中重叠项的 UI 精确同步，以及缺少精准元数据时严格拒绝执行。
    @MainActor
    func testOverlappingFrozenCategoryAndHeavyDirDeduplicateGloballyAndRejectIncompleteEvidence() throws {
        let sandbox = try makeTempDir("SG-ReclaimOverlap")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        let catRoot = fakeHome.appendingPathComponent("Library/Caches/OuterCat", isDirectory: true)
        let innerHeavy = catRoot.appendingPathComponent("NestedHeavy", isDirectory: true)
        let sharedFile = innerHeavy.appendingPathComponent("shared.bin")
        let extraHeavyFile = innerHeavy.appendingPathComponent("extra.bin")
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)
        try writeBytes(4_096, to: sharedFile)
        try writeBytes(4_096, to: extraHeavyFile)

        let sharedSnap = try snapshot(for: sharedFile, bytes: 4_096)
        let extraSnap = try snapshot(for: extraHeavyFile, bytes: 4_096)

        let outerCategory = ReclaimCandidateItem(
            id: "cat-outer",
            category: .appCaches,
            safety: .safeRecommended,
            displayName: "OuterCat",
            path: catRoot.path,
            reason: "cache",
            identity: try identity(at: catRoot.path),
            isDirectory: true,
            allocatedBytes: 4_096,
            modifiedAt: nil,
            frozenEntries: [sharedSnap]
        )
        let nestedCategory = ReclaimCandidateItem(
            id: "cat-inner",
            category: .appCaches,
            safety: .safeRecommended,
            displayName: "NestedHeavy",
            path: innerHeavy.path,
            reason: "nested cache",
            identity: try identity(at: innerHeavy.path),
            isDirectory: true,
            allocatedBytes: 4_096,
            modifiedAt: nil,
            frozenEntries: [sharedSnap]
        )
        let overlappingHeavyOnlyShared = FileHeavyDirectoryItem(
            id: "heavy-shared",
            name: "NestedHeavy",
            path: innerHeavy.path,
            identity: try identity(at: innerHeavy.path),
            directFileBytes: 4_096,
            directFileCount: 1,
            subdirectoryCount: 0,
            totalSubtreeBytes: 4_096,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [sharedSnap]
        )

        let trashMover = MockTrashMover(trashDir: mockTrash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: fakeHome, trashMover: trashMover)

        // 1. 合成分类目录 + 嵌套分类目录 + 内部重叠大目录均含同一 4096B 文件 -> 预估 4096B（非 8192B/12288B）且仅移动一次
        let dedup = cleaner.deduplicatedSelection(
            reclaimItems: [outerCategory, nestedCategory],
            largeFiles: [],
            heavyDirectories: [overlappingHeavyOnlyShared]
        )
        XCTAssertEqual(dedup.estimatedTrashBytes, 4_096, "重叠冻结文件不得重复计账")
        XCTAssertEqual(dedup.plannedFilePathCount, 1)
        XCTAssertEqual(dedup.omittedDuplicateCount, 2)

        let report = cleaner.remove(
            reclaimItems: [outerCategory, nestedCategory],
            largeFiles: [],
            heavyDirectories: [overlappingHeavyOnlyShared]
        )
        XCTAssertEqual(report.movedCount, 1)
        XCTAssertEqual(report.movedToTrashBytes, 4_096)
        XCTAssertEqual(trashMover.movedPaths.count, 1, "同一物理路径只能移动一次")

        // 2. 验证未选中但与已移走文件重叠的大目录在 applyCleanupReport 后精确剔除已移文件、保留未移文件
        let unselectedOverlappingHeavy = FileHeavyDirectoryItem(
            id: "heavy-unselected",
            name: "NestedHeavy",
            path: innerHeavy.path,
            identity: try identity(at: innerHeavy.path),
            directFileBytes: 8_192,
            directFileCount: 2,
            subdirectoryCount: 0,
            totalSubtreeBytes: 8_192,
            directFileRatio: 1.0,
            modifiedAt: nil,
            directFiles: [sharedSnap, extraSnap]
        )
        let controller = SpaceReclaimController(
            scanner: SpaceReclaimScanner(homeDirectory: fakeHome),
            cleaner: cleaner,
            stateStore: InMemorySpaceReclaimStateStore()
        )
        controller.setLiveScanResultForTesting(
            SpaceReclaimScanResult(
                reclaimItems: [outerCategory],
                largeFiles: [],
                heavyDirectories: [unselectedOverlappingHeavy],
                scannedRootPath: fakeHome.path,
                thresholdBytes: 100_000_000,
                visitedEntries: 2,
                wasTruncated: false,
                skippedDirectoryCount: 0,
                scannedAt: Date()
            )
        )
        controller.applyCleanupReport(report)
        XCTAssertTrue(controller.scanResult?.reclaimItems.isEmpty ?? false)
        XCTAssertEqual(controller.scanResult?.heavyDirectories.first?.directFiles.map(\.path), [extraHeavyFile.path])
        XCTAssertEqual(controller.scanResult?.heavyDirectories.first?.directFileBytes, 4_096)

        // 3. 缺少逻辑长度或修改戳的普通文件（例如旧快照残留）必须被严格拒绝，绝不退回仅查 inode 放行
        let incompleteLarge = LargeFileItem(
            id: extraHeavyFile.path,
            name: extraHeavyFile.lastPathComponent,
            path: extraHeavyFile.path,
            parentDirectory: innerHeavy.path,
            fileExtension: "bin",
            identity: try identity(at: extraHeavyFile.path),
            allocatedBytes: 4_096,
            logicalBytes: nil,
            modifiedAt: nil,
            modifiedStamp: nil
        )
        let blockedReport = cleaner.remove(reclaimItems: [], largeFiles: [incompleteLarge], heavyDirectories: [])
        XCTAssertEqual(blockedReport.movedCount, 0)
        XCTAssertEqual(blockedReport.failedCount, 1)
        XCTAssertEqual(blockedReport.results.first?.message.key, "cleaner.error.incomplete_scan_evidence")
        XCTAssertTrue(FileManager.default.fileExists(atPath: extraHeavyFile.path))
    }

    /// 回归测试（纯内存合成数据）：两条不同硬链接路径共享同一 FileIdentity，报告仅移动其中一条时，
    /// `didRemove` 与 UI 同步绝不能将另一未移动路径误标为已移除；同时硬链接物理体积不重复计费。
    @MainActor
    func testHardLinkCompositePathIdentitySyncDoesNotHideUnmovedSiblingPath() {
        let sharedID = FileIdentity(volumeID: 77, fileID: 88_888)
        let pathA = "/private/tmp/sg-hardlink/link-a.bin"
        let pathB = "/private/tmp/sg-hardlink/link-b.bin"

        let fileA = LargeFileItem(
            id: pathA,
            name: "link-a.bin",
            path: pathA,
            parentDirectory: "/private/tmp/sg-hardlink",
            fileExtension: "bin",
            identity: sharedID,
            allocatedBytes: 4_096,
            logicalBytes: 4_096,
            modifiedAt: nil,
            modifiedStamp: FileModificationStamp(seconds: 1_700_000_000, nanoseconds: 123)
        )
        let fileB = LargeFileItem(
            id: pathB,
            name: "link-b.bin",
            path: pathB,
            parentDirectory: "/private/tmp/sg-hardlink",
            fileExtension: "bin",
            identity: sharedID,
            allocatedBytes: 4_096,
            logicalBytes: 4_096,
            modifiedAt: nil,
            modifiedStamp: FileModificationStamp(seconds: 1_700_000_000, nanoseconds: 123)
        )

        // 预览同时勾选两条硬链接：两条路径都会被规划移动，但物理占用只计一次 4096B
        let cleaner = SpaceReclaimCleaner(homeDirectory: URL(fileURLWithPath: "/private/tmp/sg-hardlink", isDirectory: true))
        let dedup = cleaner.deduplicatedSelection(reclaimItems: [], largeFiles: [fileA, fileB], heavyDirectories: [])
        XCTAssertEqual(dedup.largeFiles.count, 2)
        XCTAssertEqual(dedup.plannedFilePathCount, 2)
        XCTAssertEqual(dedup.estimatedTrashBytes, 4_096, "同一物理 inode 的硬链接不得重复计费")

        // 仅成功移动 pathA 的合成报告：didRemove 对 pathA 为 true，对同 inode 的 pathB 必须为 false
        let report = SpaceReclaimRemovalReport(
            results: [
                SpaceReclaimRemovalOutcome(
                    id: fileA.id,
                    path: pathA,
                    displayNameMessage: .literal("link-a.bin"),
                    bytes: 4_096,
                    status: .succeeded,
                    message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓"),
                    movedFiles: [MovedFileRecord(canonicalPath: pathA, identity: sharedID)],
                    movedFileIdentities: [sharedID]
                )
            ],
            finishedAt: Date()
        )
        XCTAssertTrue(report.didRemove(largeFile: fileA, denylist: cleaner.denylist))
        XCTAssertFalse(report.didRemove(largeFile: fileB, denylist: cleaner.denylist), "未移走的另一硬链接路径绝不能因同 FileIdentity 被判为已移走")

        let controller = SpaceReclaimController(
            scanner: SpaceReclaimScanner(homeDirectory: URL(fileURLWithPath: "/private/tmp/sg-hardlink", isDirectory: true)),
            cleaner: cleaner,
            stateStore: InMemorySpaceReclaimStateStore()
        )
        controller.setLiveScanResultForTesting(
            SpaceReclaimScanResult(
                reclaimItems: [],
                largeFiles: [fileA, fileB],
                heavyDirectories: [],
                scannedRootPath: "/private/tmp/sg-hardlink",
                thresholdBytes: 1_024,
                visitedEntries: 2,
                wasTruncated: false,
                skippedDirectoryCount: 0,
                scannedAt: Date()
            )
        )
        controller.applyCleanupReport(report)
        XCTAssertEqual(controller.scanResult?.largeFiles.map(\.path), [pathB], "UI 同步后必须保留未移走的硬链接路径 B")
    }

    /// 回归测试（纯合成数据）：同一物理 inode 的两条硬链接分属不同执行步骤时，预览与执行报告均按全局物理身份去重计为 4096B，
    /// 同时保留两条路径的成功计数；同根不同冻结清单（分类含子目录 + 大目录仅直属）规划取并集，且只清大目录时分类视图保留未移子目录文件。
    @MainActor
    func testCrossStepHardLinkBytesDeduplicationAndSamePathCrossViewManifestSync() {
        let sharedID = FileIdentity(volumeID: 88, fileID: 99_999)
        let hardLinkA = "/private/tmp/sg-cross-step/dir-a/a.bin"
        let hardLinkB = "/private/tmp/sg-cross-step/dir-b/b.bin"
        let stamp = FileModificationStamp(seconds: 1_700_000_100, nanoseconds: 456)

        // 1. 跨步骤硬链接：预览与合成成功报告物理体积均应为 4096B（非 8192B），且保留两条路径成功计数
        let fileA = LargeFileItem(
            id: hardLinkA,
            name: "a.bin",
            path: hardLinkA,
            parentDirectory: "/private/tmp/sg-cross-step/dir-a",
            fileExtension: "bin",
            identity: sharedID,
            allocatedBytes: 4_096,
            logicalBytes: 4_096,
            modifiedAt: nil,
            modifiedStamp: stamp
        )
        let fileB = LargeFileItem(
            id: hardLinkB,
            name: "b.bin",
            path: hardLinkB,
            parentDirectory: "/private/tmp/sg-cross-step/dir-b",
            fileExtension: "bin",
            identity: sharedID,
            allocatedBytes: 4_096,
            logicalBytes: 4_096,
            modifiedAt: nil,
            modifiedStamp: stamp
        )

        let cleaner = SpaceReclaimCleaner(homeDirectory: URL(fileURLWithPath: "/private/tmp/sg-cross-step", isDirectory: true))
        let preview = cleaner.deduplicatedSelection(reclaimItems: [], largeFiles: [fileA, fileB], heavyDirectories: [])
        XCTAssertEqual(preview.estimatedTrashBytes, 4_096)
        XCTAssertEqual(preview.plannedFilePathCount, 2)

        let crossStepReport = SpaceReclaimRemovalReport(
            results: [
                SpaceReclaimRemovalOutcome(
                    id: fileA.id,
                    path: hardLinkA,
                    displayNameMessage: .literal("a.bin"),
                    bytes: 4_096,
                    status: .succeeded,
                    message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓"),
                    movedFiles: [MovedFileRecord(canonicalPath: hardLinkA, identity: sharedID)],
                    movedFileIdentities: [sharedID]
                ),
                SpaceReclaimRemovalOutcome(
                    id: fileB.id,
                    path: hardLinkB,
                    displayNameMessage: .literal("b.bin"),
                    bytes: 4_096,
                    status: .succeeded,
                    message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓"),
                    movedFiles: [MovedFileRecord(canonicalPath: hardLinkB, identity: sharedID)],
                    movedFileIdentities: [sharedID]
                )
            ],
            finishedAt: Date()
        )
        XCTAssertEqual(crossStepReport.movedCount, 2, "两条硬链接路径均成功移走，应保留两条成功计数")
        XCTAssertEqual(crossStepReport.movedToTrashBytes, 4_096, "同一物理 inode 跨步骤移走时，物理占用合计必须去重为 4096B")

        // 2. 同根不同冻结清单：分类 Cache 含直属文件 + 子目录文件，大目录同路径仅含直属文件
        let cachePath = "/private/tmp/sg-cross-step/Library/Caches/SharedCache"
        let dirID = FileIdentity(volumeID: 88, fileID: 100_001)
        let directPath = cachePath + "/direct.bin"
        let subPath = cachePath + "/Sub/nested.bin"
        let directSnap = DirectFileSnapshot(
            name: "direct.bin",
            path: directPath,
            identity: FileIdentity(volumeID: 88, fileID: 100_002),
            allocatedBytes: 4_096,
            logicalBytes: 4_096,
            modifiedStamp: stamp
        )
        let subSnap = DirectFileSnapshot(
            name: "nested.bin",
            path: subPath,
            identity: FileIdentity(volumeID: 88, fileID: 100_003),
            allocatedBytes: 8_192,
            logicalBytes: 8_192,
            modifiedStamp: stamp
        )

        let categoryCache = ReclaimCandidateItem(
            id: cachePath,
            category: .appCaches,
            safety: .safeRecommended,
            displayName: "SharedCache",
            path: cachePath,
            reason: "cache",
            identity: dirID,
            isDirectory: true,
            allocatedBytes: 12_288,
            modifiedAt: nil,
            frozenEntries: [directSnap, subSnap]
        )
        let heavySamePath = FileHeavyDirectoryItem(
            id: cachePath,
            name: "SharedCache",
            path: cachePath,
            identity: dirID,
            directFileBytes: 4_096,
            directFileCount: 1,
            subdirectoryCount: 1,
            totalSubtreeBytes: 12_288,
            directFileRatio: 0.33,
            modifiedAt: nil,
            directFiles: [directSnap]
        )

        // 2a. 同根两个不同冻结清单同时传入规划时，必须取文件并集（direct + sub = 12288B），不能因同目录路径丢弃子目录独有文件
        let categoryOnlyDirect = ReclaimCandidateItem(
            id: cachePath + "#direct",
            category: .appCaches,
            safety: .safeRecommended,
            displayName: "SharedCacheDirect",
            path: cachePath,
            reason: "cache",
            identity: dirID,
            isDirectory: true,
            allocatedBytes: 4_096,
            modifiedAt: nil,
            frozenEntries: [directSnap]
        )
        let unionPlan = cleaner.buildExecutionPlan(
            reclaimItems: [categoryOnlyDirect, categoryCache],
            largeFiles: [],
            heavyDirectories: [heavySamePath]
        )
        XCTAssertEqual(unionPlan.selection.plannedFilePathCount, 2, "同根不同冻结清单必须取所选路径并集，绝不丢弃第二个清单中的独有子目录文件")
        XCTAssertEqual(unionPlan.selection.estimatedTrashBytes, 12_288)

        // 2b. 仅选中大目录并成功移走 direct.bin：大目录从列表移除，但同 id 的分类 Cache 必须保留且只剩未移走的 Sub/nested.bin
        let heavyOnlyReport = SpaceReclaimRemovalReport(
            results: [
                SpaceReclaimRemovalOutcome(
                    id: heavySamePath.id,
                    path: cachePath,
                    displayNameMessage: .literal("SharedCache"),
                    bytes: 4_096,
                    status: .succeeded,
                    message: LocalizedMessage(key: "reclaim.success.direct_files", arguments: ["1"], fallback: "已移走 1 个文件"),
                    movedFiles: [MovedFileRecord(canonicalPath: directPath, identity: directSnap.identity)],
                    movedFileIdentities: [directSnap.identity]
                )
            ],
            finishedAt: Date()
        )
        let controller = SpaceReclaimController(
            scanner: SpaceReclaimScanner(homeDirectory: URL(fileURLWithPath: "/private/tmp/sg-cross-step", isDirectory: true)),
            cleaner: cleaner,
            stateStore: InMemorySpaceReclaimStateStore()
        )
        controller.setLiveScanResultForTesting(
            SpaceReclaimScanResult(
                reclaimItems: [categoryCache],
                largeFiles: [],
                heavyDirectories: [heavySamePath],
                scannedRootPath: "/private/tmp/sg-cross-step",
                thresholdBytes: 1_024,
                visitedEntries: 2,
                wasTruncated: false,
                skippedDirectoryCount: 0,
                scannedAt: Date()
            )
        )
        controller.applyCleanupReport(heavyOnlyReport)
        XCTAssertTrue(controller.scanResult?.heavyDirectories.isEmpty ?? false, "大目录直属文件已全部移走，应从大目录列表移除")
        XCTAssertEqual(controller.scanResult?.reclaimItems.count, 1, "同路径分类条目中子目录文件尚未移走，绝不能仅凭同 id 隐藏整项")
        XCTAssertEqual(controller.scanResult?.reclaimItems.first?.frozenEntries?.map(\.path), [subPath])
        XCTAssertEqual(controller.scanResult?.reclaimItems.first?.allocatedBytes, 8_192)
    }
}

extension SpaceReclaimCleanerTests {
    func testFullScanAndCleanupAcrossFrozenBatches() throws {
        let root = try makeTempDir("SG-Batches")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let cache = home.appendingPathComponent("Library/Caches/org.example.big")
        let trash = root.appendingPathComponent("MockTrash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        for index in 0..<4097 {
            try Data(repeating: 42, count: 4096).write(to: cache.appendingPathComponent(String(index)))
        }
        let scanner = SpaceReclaimScanner(homeDirectory: home, temporaryDirectory: trash, throttled: false)
        let scan = scanner.scanAll(largeScanRoot: home, thresholdBytes: 1)
        let item = try XCTUnwrap(scan.reclaimItems.first { $0.path == cache.path })
        XCTAssertEqual(item.frozenEntries?.count, 4097)
        XCTAssertTrue(item.isMeasurementComplete)
        XCTAssertEqual(scan.largeFiles.count, 4097)
        XCTAssertEqual(scan.heavyDirectories.first?.directFiles.count, 4097)
        let database = ReclaimHistory(url: root.appendingPathComponent("state.sqlite"))
        let state = PersistedSpaceReclaimState(thresholdBytes: 1, customLargeScanRootPath: home.path,
                                               collapsedCategories: [], scanResult: scan)
        try database.save(state)
        XCTAssertEqual(try database.load(), state)
        let late = cache.appendingPathComponent("late")
        try Data([1]).write(to: late)
        let mover = MockTrashMover(trashDir: trash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: home, trashMover: mover)
        let report = cleaner.remove(reclaimItems: [item], largeFiles: [], heavyDirectories: scan.heavyDirectories)
        XCTAssertEqual(report.failedCount, 0)
        XCTAssertEqual(mover.movedPaths.count, 4097)
        XCTAssertTrue(FileManager.default.fileExists(atPath: late.path))
    }

    func testFullScanBeyondOldDepthAndDirectoryLimit() throws {
        let root = try makeTempDir("SG-Depth")
        defer { try? FileManager.default.removeItem(at: root) }
        let deep = root.appendingPathComponent(String(repeating: "d/", count: 40))
        for index in 0..<121 {
            let folder = deep.appendingPathComponent(String(index))
            try writeBytes(4096, to: folder.appendingPathComponent("first"))
            try writeBytes(4096, to: folder.appendingPathComponent("second"))
        }
        let scanner = SpaceReclaimScanner(homeDirectory: root)
        let result = scanner.scanLargeFilesAndHeavyDirectoriesDetailed(rootURL: root, thresholdBytes: 1)
        XCTAssertEqual(result.largeFiles.count, 242)
        XCTAssertEqual(result.heavyDirectories.count, 121)
        XCTAssertFalse(result.wasTruncated)
    }
}
