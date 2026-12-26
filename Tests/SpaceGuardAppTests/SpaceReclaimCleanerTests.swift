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

    func testCleanerPreservesSubdirectoriesProtectedUserFoldersAndGuardsTOCTOURace() throws {
        let sandbox = try makeTempDir("SG-ReclaimClean")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let mockTrash = sandbox.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        let trashMover = MockTrashMover(trashDir: mockTrash)
        let cleaner = SpaceReclaimCleaner(homeDirectory: fakeHome, trashMover: trashMover)

        // 用例 A：含子目录的密集目录 -> 仅清直属普通文件，保留子目录和父目录本身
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
            modifiedAt: nil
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
            modifiedAt: nil
        )
        XCTAssertTrue(SpaceReclaimCleaner.isProtectedContainerFolder(path: downloadsDir.path, homeDirectory: fakeHome))
        XCTAssertEqual(cleaner.cleanMode(for: downloadsItem), .directFilesOnly)

        // 用例 C：普通纯叶目录 -> 整目录移入废纸篓
        let leafDir = fakeHome.appendingPathComponent("Exports/OldFrames", isDirectory: true)
        try writeBytes(16_384, to: leafDir.appendingPathComponent("f1.png"))
        try writeBytes(16_384, to: leafDir.appendingPathComponent("f2.png"))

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
            modifiedAt: nil
        )
        XCTAssertEqual(cleaner.cleanMode(for: leafItem), .wholeDirectory)

        // 用例 D：TOCTOU 竞态防护 —— 扫描时是纯叶目录，清理前并发出现新子目录，必须自动降级为仅清直属文件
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
            modifiedAt: nil
        )
        let lateSubFile = raceDir.appendingPathComponent("LateCreatedSub/fresh.txt")
        try writeBytes(4_096, to: lateSubFile)

        // 用例 E：Denylist 保护的 ~/.ssh 必须阻断
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        let sshKey = sshDir.appendingPathComponent("id_ed25519")
        try writeBytes(4_096, to: sshKey)
        let deniedCandidate = ReclaimCandidateItem(
            id: sshDir.path,
            category: .appAndTempCache,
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

        // 验证 Mixed：直属文件已移走，父目录和子目录完好保留
        XCTAssertFalse(FileManager.default.fileExists(atPath: mixedFile1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mixedFile2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepSubFile.path))

        // 验证 ~/Downloads：直属文件已移走，Downloads 目录自身完好保留
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadsDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dlFile1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dlFile2.path))

        // 验证纯叶目录 OldFrames：整目录已移走
        XCTAssertFalse(FileManager.default.fileExists(atPath: leafDir.path))

        // 验证 TOCTOU 降级：RaceLeaf 旧直属文件已移走，后建子目录完好保留
        XCTAssertFalse(FileManager.default.fileExists(atPath: raceDirectFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lateSubFile.path))

        // 验证 ~/.ssh 完好未动
        XCTAssertTrue(FileManager.default.fileExists(atPath: sshKey.path))
    }
}
