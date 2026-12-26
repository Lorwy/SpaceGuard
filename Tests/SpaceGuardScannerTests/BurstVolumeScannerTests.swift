import Darwin
import Foundation
@testable import SpaceGuardScanner
import XCTest

final class BurstVolumeScannerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("SG10-BulkSize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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
}
