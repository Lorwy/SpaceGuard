import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardScanner
import XCTest
import SwiftUI

@MainActor
final class VolumeScanViewTests: XCTestCase {
    func testProductionHostDoesNotStartScanOrOpenSettingsOnMount() {
        let checker = FDAChecker(openURLHandler: { _ in XCTFail("unexpected settings request") })
        let model = VolumeScanModel()
        for english in [false, true] {
            let view = VolumeScanView(checker: checker, english: english, model: model)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 800, height: 530)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
        XCTAssertNil(model.target)
        XCTAssertNil(model.output)
        XCTAssertFalse(model.busy)
    }

    func testPartialPathIsRejectedBeforeScanning() {
        let model = VolumeScanModel()
        model.choose(URL(fileURLWithPath: "/private/tmp", isDirectory: true))
        XCTAssertEqual(model.failure, .invalidRoot)
        model.start(depth: 5)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.output)
    }

    /// 仅本机显式提供本次建好的无个人数据的临时测试卷；普通测试绝不隐式选择用户磁盘。
    func testOptInDisposableMountedVolumeThroughProductionController() async throws {
        guard let name = ProcessInfo.processInfo.environment["SG_DISPOSABLE_VOLUME_437"],
              name.hasPrefix("SG437-"), name.count > 6,
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 }) else {
            throw XCTSkip("Requires a dedicated SG437 test volume")
        }
        let root = URL(fileURLWithPath: "/Volumes/\(name)", isDirectory: true)
        let target = try VolumeScanTarget.select(root)
        let file = root.appendingPathComponent("Projects/A/B/C/D/E/real")
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        let amount = Int64(info.st_blocks) * 512
        XCTAssertGreaterThan(amount, 0)
        let model = VolumeScanModel()
        model.choose(root)
        XCTAssertEqual(model.target, target)
        model.start(depth: 5)
        model.cancel()
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.output)
        XCTAssertEqual(model.failure, .cancelled)
        let host = NSHostingView(rootView: VolumeScanView(checker: FDAChecker(), english: false, model: model))
        host.frame = NSRect(x: 0, y: 0, width: 860, height: 620)
        host.layoutSubtreeIfNeeded()
        for depth in [5, 6] {
            model.start(depth: depth)
            for _ in 0..<500 where model.busy { try await Task.sleep(for: .milliseconds(20)) }
            let output = try XCTUnwrap(model.output, "depth=\(depth) failure=\(String(describing: model.failure)) busy=\(model.busy)")
            XCTAssertEqual(output.report.depth, depth)
            XCTAssertEqual(output.report.rootIdentity, target.rootIdentity)
            XCTAssertEqual(output.report.volumeUUID, target.volumeUUID)
            let path = depth == 5 ? "Projects/A/B/C/D" : "Projects/A/B/C/D/E"
            let row = try XCTUnwrap(output.report.rows.first { $0.relativePath == path })
            XCTAssertEqual(row.allocatedBytes, amount)
            XCTAssertFalse(output.report.rows.contains { $0.relativePath.hasSuffix("/real") })
            XCTAssertTrue(output.byLevel[depth].contains { output.report.rows[$0].relativePath == path })
            XCTAssertNotNil(output.report.boundaries[.denied])
            XCTAssertNotNil(output.report.boundaries[.link])
            XCTAssertNotNil(output.report.boundaries[.otherVolume])
            XCTAssertFalse(output.report.rows.contains { $0.relativePath.hasPrefix("OnlyMount") })
            XCTAssertNil(output.report.rows.first?.allocatedBytes)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }
}
