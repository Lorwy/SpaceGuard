import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardScanner
import XCTest

final class BurstVolumeScannerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("SG10-BulkSize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func dirIdentity(at path: String) throws -> FileIdentity {
        var st = stat()
        XCTAssertEqual(Darwin.lstat(path, &st), 0)
        return FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
            fileID: UInt64(st.st_ino)
        )
    }

    func testFastAllocatedBytesDeduplicatesHardlinksAndIgnoresSymlinks() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let targetDir = root.appendingPathComponent("Target", isDirectory: true)
        let outsideDir = root.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let fileA = targetDir.appendingPathComponent("a.bin")
        try Data(repeating: 0x33, count: 16_384).write(to: fileA)
        // 硬链接同一文件，不应重复计体积
        let hardlinkB = targetDir.appendingPathComponent("b_hardlink.bin")
        try FileManager.default.linkItem(at: fileA, to: hardlinkB)

        // 外部大文件 + 指向它的符号链接，绝不可跟随计入体积
        let bigOutside = outsideDir.appendingPathComponent("big.bin")
        try Data(repeating: 0x44, count: 1_048_576).write(to: bigOutside)
        try FileManager.default.createSymbolicLink(
            at: targetDir.appendingPathComponent("escape_link"),
            withDestinationURL: outsideDir
        )

        var st = stat()
        XCTAssertEqual(Darwin.lstat(fileA.path, &st), 0)
        let singleFileBlocksBytes = Int64(st.st_blocks) * 512

        let calculated = try XCTUnwrap(BurstVolumeScanner.fastAllocatedBytes(atPath: targetDir.path))
        XCTAssertEqual(calculated, singleFileBlocksBytes)
    }

    func testPruneNestedBranchesEliminatesDescendantsAndClipsToMaxDepth() {
        let raw: Set<String> = [
            "Users/lorwy/Library/Caches/AppA/Sub1/Sub2",
            "Users/lorwy/Library/Caches",
            "Users/lorwy/Downloads/BigISO",
            "opt/homebrew/Cellar/rust/1.80/lib/extra"
        ]
        let pruned = BurstVolumeScanner.pruneNestedBranches(raw, maxDepth: 5)
        XCTAssertEqual(pruned, [
            "Users/lorwy/Downloads/BigISO",
            "Users/lorwy/Library/Caches",
            "opt/homebrew/Cellar/rust/1.80"
        ])
    }

    func testCaptureIncrementalUpdatesGrowingNewAndDeletedBranchesWithExactAncestorPropagation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let alphaSub = root.appendingPathComponent("Alpha/Sub", isDirectory: true)
        let betaSub = root.appendingPathComponent("Beta/Keep", isDirectory: true)
        try FileManager.default.createDirectory(at: alphaSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaSub, withIntermediateDirectories: true)

        let alphaFile = alphaSub.appendingPathComponent("a.bin")
        let betaFile = betaSub.appendingPathComponent("b.bin")
        try Data(repeating: 0x11, count: 8_192).write(to: alphaFile)
        try Data(repeating: 0x22, count: 16_384).write(to: betaFile)

        let target = VolumeScanTarget(
            rootPath: root.path,
            rootIdentity: try dirIdentity(at: root.path),
            volumeUUID: UUID()
        )

        // 1. 建立初始完整 5 层快照
        let baseline = try await BurstVolumeScanner.capture(target, depth: 5)
        let initialAlpha = try XCTUnwrap(baseline.directoryBytes["Alpha/Sub"])
        let initialBeta = try XCTUnwrap(baseline.directoryBytes["Beta/Keep"])
        XCTAssertEqual(baseline.directoryBytes["Alpha"], initialAlpha)
        XCTAssertEqual(baseline.rootObservedBytes, initialAlpha + initialBeta)

        // 2. 在 Alpha/Sub 下追加写入新大文件，并新建子目录 Alpha/Sub/Deep
        let extraFile = alphaSub.appendingPathComponent("burst.bin")
        try Data(repeating: 0x77, count: 131_072).write(to: extraFile)
        var extraStat = stat()
        XCTAssertEqual(Darwin.lstat(extraFile.path, &extraStat), 0)
        let addedBytes = Int64(extraStat.st_blocks) * 512

        // 只增量复扫 Alpha/Sub，不触碰 Beta
        let growOutcome = try await BurstVolumeScanner.captureIncremental(
            target,
            previous: baseline,
            dirtyBranches: ["Alpha/Sub"]
        )
        guard case let .updated(afterGrow, branchCount) = growOutcome else {
            XCTFail("期望局部增量复扫成功")
            return
        }
        XCTAssertEqual(branchCount, 1)
        XCTAssertEqual(afterGrow.directoryBytes["Alpha/Sub"], initialAlpha + addedBytes)
        XCTAssertEqual(afterGrow.directoryBytes["Alpha"], initialAlpha + addedBytes)
        XCTAssertEqual(afterGrow.directoryBytes["Beta/Keep"], initialBeta)
        XCTAssertEqual(afterGrow.rootObservedBytes, initialAlpha + initialBeta + addedBytes)

        // 3. 删除 Alpha/Sub，增量复扫应移除该目录并精确回扣祖先与根总量
        try FileManager.default.removeItem(at: alphaSub)
        let deleteOutcome = try await BurstVolumeScanner.captureIncremental(
            target,
            previous: afterGrow,
            dirtyBranches: ["Alpha/Sub"]
        )
        guard case let .updated(afterDelete, _) = deleteOutcome else {
            XCTFail("期望删除分支后局部增量复扫成功")
            return
        }
        XCTAssertNil(afterDelete.directoryBytes["Alpha/Sub"])
        XCTAssertEqual(afterDelete.directoryBytes["Alpha"], 0)
        XCTAssertEqual(afterDelete.directoryBytes["Beta/Keep"], initialBeta)
        XCTAssertEqual(afterDelete.rootObservedBytes, initialBeta)
    }

    func testMinTrackedDirectoryBytesPrunesDeepTinyDirectoriesWhilePreservingAncestorTotals() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let tinyDir = root.appendingPathComponent("Top/Mid/Tiny", isDirectory: true)
        let largeDir = root.appendingPathComponent("Top/Mid/Large", isDirectory: true)
        try FileManager.default.createDirectory(at: tinyDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: largeDir, withIntermediateDirectories: true)

        let tinyFile = tinyDir.appendingPathComponent("small.bin")
        let largeFile = largeDir.appendingPathComponent("big.bin")
        try Data(repeating: 0x10, count: 4_096).write(to: tinyFile)
        try Data(repeating: 0x20, count: 65_536).write(to: largeFile)

        var tinyStat = stat()
        var largeStat = stat()
        XCTAssertEqual(Darwin.lstat(tinyFile.path, &tinyStat), 0)
        XCTAssertEqual(Darwin.lstat(largeFile.path, &largeStat), 0)
        let tinyBytes = Int64(tinyStat.st_blocks) * 512
        let largeBytes = Int64(largeStat.st_blocks) * 512

        let target = VolumeScanTarget(
            rootPath: root.path,
            rootIdentity: try dirIdentity(at: root.path),
            volumeUUID: UUID()
        )

        let snapshot = try await BurstVolumeScanner.capture(
            target,
            depth: 5,
            minTrackedDirectoryBytes: 32_768
        )
        // 3 层微小目录应被剪除，3 层大目录保留，1–2 层祖先与卷根汇总完全精确
        XCTAssertNil(snapshot.directoryBytes["Top/Mid/Tiny"])
        XCTAssertEqual(snapshot.directoryBytes["Top/Mid/Large"], largeBytes)
        XCTAssertEqual(snapshot.directoryBytes["Top/Mid"], tinyBytes + largeBytes)
        XCTAssertEqual(snapshot.directoryBytes["Top"], tinyBytes + largeBytes)
        XCTAssertEqual(snapshot.rootObservedBytes, tinyBytes + largeBytes)

        // 堆页归还接口可安全调用
        MemoryFootprintRelief.releaseUnusedHeapPages()
    }
}
