import AppKit
import Darwin
import os
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardDedupe
import SwiftUI
import XCTest

final class SelectedDirectoryDedupeSummaryTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let resolved = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let directory = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("SpaceGuard-dedupe-summary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeCluster(
        volumeID: UInt64 = 1,
        fileID: UInt64,
        paths: [String],
        logicalBytes: Int64
    ) -> HardLinkCluster {
        HardLinkCluster(
            identity: FileIdentity(volumeID: volumeID, fileID: fileID),
            paths: paths,
            resolvedPaths: paths,
            logicalBytes: logicalBytes,
            allocatedBytes: logicalBytes,
            modifiedAt: nil,
            linkCount: UInt64(paths.count),
            cloneStatus: .unknown
        )
    }

    func testRealTempDirectoryProjectsVerifiedSingleCopyLogicalSize() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = root.appendingPathComponent("A", isDirectory: true)
        let dirB = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let payload1024 = Data(repeating: 0x41, count: 1_024)
        let payload2048 = Data(repeating: 0x42, count: 2_048)

        let a1 = dirA.appendingPathComponent("small.bin")
        let b1 = dirB.appendingPathComponent("small.bin")
        let b1HardLink = dirB.appendingPathComponent("small-link.bin")
        let a2 = dirA.appendingPathComponent("large.bin")
        let b2 = dirB.appendingPathComponent("large.bin")

        try payload1024.write(to: a1)
        try payload1024.write(to: b1)
        try FileManager.default.linkItem(at: b1, to: b1HardLink)
        try payload2048.write(to: a2)
        try payload2048.write(to: b2)

        let outcome = await SelectedDirectoryDedupeAnalyzer.run(root)
        guard case let .completeWithPhysicalCopies(groups) = outcome else {
            return XCTFail("自建临时目录应返回完整物理副本分组")
        }
        XCTAssertEqual(groups.count, 2)
        let sizes = groups.compactMap(\.logicalBytes).sorted()
        XCTAssertEqual(sizes, [1_024, 2_048])
        for group in groups {
            XCTAssertEqual(group.copies.count, 2, "硬链接别名不应计为新的物理副本")
        }
    }

    @MainActor
    func testUnverifiedOrPartialProjectionNeverExposesLogicalSizeOrSummary() {
        let prefix = Array("/Synthetic/Root/".utf8)
        let sharedID = FileIdentity(volumeID: 1, fileID: 100)
        let validGroup = DuplicateGroup(
            sha256Hex: String(repeating: "a", count: 64),
            logicalBytes: 4_096,
            clusters: [
                makeCluster(fileID: 10, paths: ["/Synthetic/Root/a1"], logicalBytes: 4_096),
                makeCluster(fileID: 11, paths: ["/Synthetic/Root/b1"], logicalBytes: 4_096)
            ],
            observedDuplicateAllocatedBytes: 4_096,
            estimatedReclaimableBytes: nil
        )

        let partial = SelectedDirectoryDedupeAnalyzer.project([validGroup], prefix: prefix, volume: 1, allowsPreview: false)
        guard case .partial = partial else {
            return XCTFail("allowsPreview 为 false 时应返回 .partial")
        }

        let conflictingA = DuplicateGroup(
            sha256Hex: String(repeating: "b", count: 64),
            logicalBytes: 512,
            clusters: [
                makeCluster(volumeID: sharedID.volumeID, fileID: sharedID.fileID, paths: ["/Synthetic/Root/c1"], logicalBytes: 512),
                makeCluster(fileID: 12, paths: ["/Synthetic/Root/c2"], logicalBytes: 512)
            ],
            observedDuplicateAllocatedBytes: 512,
            estimatedReclaimableBytes: nil
        )
        let conflictingB = DuplicateGroup(
            sha256Hex: String(repeating: "c", count: 64),
            logicalBytes: 512,
            clusters: [
                makeCluster(volumeID: sharedID.volumeID, fileID: sharedID.fileID, paths: ["/Synthetic/Root/d1"], logicalBytes: 512),
                makeCluster(fileID: 13, paths: ["/Synthetic/Root/d2"], logicalBytes: 512)
            ],
            observedDuplicateAllocatedBytes: 512,
            estimatedReclaimableBytes: nil
        )
        let zeroVolume = DuplicateGroup(
            sha256Hex: String(repeating: "d", count: 64),
            logicalBytes: 256,
            clusters: [
                makeCluster(volumeID: 0, fileID: 20, paths: ["/Synthetic/Root/z1"], logicalBytes: 256),
                makeCluster(volumeID: 0, fileID: 21, paths: ["/Synthetic/Root/z2"], logicalBytes: 256)
            ],
            observedDuplicateAllocatedBytes: 256,
            estimatedReclaimableBytes: nil
        )
        let projected = SelectedDirectoryDedupeAnalyzer.project(
            [validGroup, conflictingA, conflictingB, zeroVolume],
            prefix: prefix,
            volume: 1,
            allowsPreview: true
        )
        guard case let .completeWithPhysicalCopies(groups) = projected else {
            return XCTFail("至少应保留一个有效物理副本组")
        }
        XCTAssertEqual(groups.count, 4)
        XCTAssertEqual(groups[0].logicalBytes, 4_096)
        XCTAssertEqual(groups[0].copies.count, 2)
        for index in 1...3 {
            XCTAssertTrue(groups[index].copies.isEmpty)
            XCTAssertNil(groups[index].logicalBytes)
        }

        let zhView = SelectedDirectoryDedupeView(isEnglish: false)
        let enView = SelectedDirectoryDedupeView(isEnglish: true)
        XCTAssertEqual(zhView.singleCopyLogicalSizeText(nil), "单份逻辑大小：未知")
        XCTAssertEqual(zhView.singleCopyLogicalSizeText(-1), "单份逻辑大小：未知")
        XCTAssertEqual(enView.singleCopyLogicalSizeText(nil), "Single-copy logical size: Unknown")
        XCTAssertEqual(enView.singleCopyLogicalSizeText(-1), "Single-copy logical size: Unknown")
        XCTAssertEqual(zhView.singleCopyLogicalSizeText(1_024), "单份逻辑大小：\(GrowthDiffViewModel.formatBytes(1_024))")
        XCTAssertEqual(enView.singleCopyLogicalSizeText(1_024), "Single-copy logical size: \(GrowthDiffViewModel.formatBytes(1_024))")

        // 完整结果但所有重复组都未核验（.complete）应显示未知大小，部分覆盖（.partial）保持仅列路径
        XCTAssertTrue(zhView.showsUnknownSizeForGroups(.complete([["a", "b"]])))
        XCTAssertTrue(enView.showsUnknownSizeForGroups(.complete([["a", "b"]])))
        XCTAssertFalse(zhView.showsUnknownSizeForGroups(.partial([["a", "b"]])))
        XCTAssertFalse(zhView.showsUnknownSizeForGroups(.overBudget))
        XCTAssertFalse(zhView.showsUnknownSizeForGroups(.unavailable))
        XCTAssertFalse(zhView.showsUnknownSizeForGroups(.cancelled))
    }

    @MainActor
    func testRetentionSummaryTracksUncheckedCopiesAndClearsOnInvalidation() async throws {
        let copyA = SelectedDedupePhysicalCopy(aliases: ["A/file"])
        let copyB = SelectedDedupePhysicalCopy(aliases: ["B/file"])
        let editable = SelectedDedupeDisplayGroup(
            paths: ["A/file", "B/file"],
            copies: [copyA, copyB],
            logicalBytes: 1_024
        )
        let unverified = SelectedDedupeDisplayGroup(
            paths: ["Hidden/a", "Hidden/b"],
            copies: []
        )
        let singleCopy = SelectedDedupeDisplayGroup(
            paths: ["Single/x"],
            copies: [SelectedDedupePhysicalCopy(aliases: ["Single/x"])],
            logicalBytes: 512
        )
        let sample = SelectedDirectoryDedupeResult.completeWithPhysicalCopies([editable, unverified, singleCopy])

        let controller = SelectedDirectoryDedupeController { _ in sample }
        let root = URL(fileURLWithPath: "/Synthetic/Root", isDirectory: true)
        let other = URL(fileURLWithPath: "/Synthetic/Other", isDirectory: true)

        controller.select(root)
        XCTAssertNil(controller.retentionSummary)
        controller.requestConfirmation()
        let token = try XCTUnwrap(controller.confirmation)
        XCTAssertNil(controller.retentionSummary)
        await controller.confirm(token)?.value

        let revision = try XCTUnwrap(controller.retentionRevision)
        XCTAssertEqual(
            controller.retentionSummary,
            .init(groupCount: 3, editableGroupCount: 1, physicalCopyCount: 2, uncheckedCopyCount: 0)
        )

        controller.setRetained(false, copyID: copyA.id, groupID: editable.id, revision: revision)
        XCTAssertEqual(controller.retentionSummary?.uncheckedCopyCount, 1)

        // 每组至少保留一份，最后一份取消请求必须被忽略
        controller.setRetained(false, copyID: copyB.id, groupID: editable.id, revision: revision)
        XCTAssertEqual(controller.retentionSummary?.uncheckedCopyCount, 1)

        controller.setRetained(true, copyID: copyA.id, groupID: editable.id, revision: revision)
        XCTAssertEqual(controller.retentionSummary?.uncheckedCopyCount, 0)

        controller.requestConfirmation()
        XCTAssertNil(controller.retentionSummary)

        controller.select(other)
        XCTAssertNil(controller.retentionSummary)

        controller.leave()
        XCTAssertNil(controller.retentionSummary)

        let nonEditableResults: [SelectedDirectoryDedupeResult] = [
            .complete([["a", "b"]]),
            .completeWithPhysicalCopies([]),
            .partial([["a", "b"]]),
            .overBudget,
            .unavailable,
            .cancelled
        ]
        for nonEditable in nonEditableResults {
            let otherController = SelectedDirectoryDedupeController { _ in nonEditable }
            otherController.select(root)
            otherController.requestConfirmation()
            await otherController.confirm(try XCTUnwrap(otherController.confirmation))?.value
            XCTAssertNil(otherController.retentionSummary)
        }
    }

    @MainActor
    func testDraftGroupsKeepOriginalOrderAliasesAndLatestRevision() async throws {
        func group(_ paths: [[String]]) -> SelectedDedupeDisplayGroup {
            .init(paths: paths.flatMap { $0 }, copies: paths.map { .init(aliases: $0) })
        }
        let first = group([["A/linked", "A/second-name"], ["B/other"]])
        let untouched = group([["B/middle"], ["C/middle"]])
        let third = group([["A/one"], ["A/two"], ["B/last"]])
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let controller = SelectedDirectoryDedupeController { _ in
            reads.withLock { $0 += 1 }
            return .completeWithPhysicalCopies([first, untouched, third])
        }
        controller.select(URL(fileURLWithPath: "/Synthetic/Start", isDirectory: true))
        controller.requestConfirmation()
        await controller.confirm(try XCTUnwrap(controller.confirmation))?.value
        let revision = try XCTUnwrap(controller.retentionRevision)
        XCTAssertTrue(controller.draftGroups.isEmpty)
        controller.setRetained(false, copyID: third.copies[1].id, groupID: third.id, revision: revision)
        controller.setRetained(false, copyID: first.copies[0].id, groupID: first.id, revision: revision)
        controller.setRetained(false, copyID: first.copies[1].id, groupID: first.id, revision: revision)
        controller.prefer(Data("A/".utf8), revision: revision)
        let groups = controller.draftGroups
        XCTAssertEqual(groups.map(\.index), [0, 2])
        XCTAssertEqual(groups.map(\.id), [first.id, third.id])
        let initial = try XCTUnwrap(groups.first)
        XCTAssertEqual(initial.excluded.map(\.source), [first.copies[0]])
        XCTAssertEqual(initial.retained.map(\.source), [first.copies[1]])
        XCTAssertEqual(initial.excluded.first?.source.aliases, ["A/linked", "A/second-name"])
        XCTAssertEqual(initial.excluded.first?.conflictsWithPreference, true)
        XCTAssertEqual(groups.last?.excluded.first?.conflictsWithPreference, false)
        XCTAssertEqual(groups.last?.retained.map(\.number), [1, 3])
        XCTAssertEqual(controller.retentionSummary?.uncheckedCopyCount, 2)
        controller.prefer(nil, revision: revision)
        XCTAssertEqual(controller.draftGroups.first?.excluded.first?.conflictsWithPreference, false)
        controller.setRetained(true, copyID: first.copies[0].id, groupID: first.id, revision: revision)
        XCTAssertEqual(controller.draftGroups.map(\.index), [2])
        XCTAssertEqual(reads.withLock { $0 }, 1)

        controller.requestConfirmation()
        XCTAssertTrue(controller.draftGroups.isEmpty)
        await controller.confirm(try XCTUnwrap(controller.confirmation))?.value
        XCTAssertTrue(controller.draftGroups.isEmpty)
        let next = try XCTUnwrap(controller.retentionRevision)
        controller.setRetained(false, copyID: third.copies[1].id, groupID: third.id, revision: next)
        controller.setRetained(true, copyID: third.copies[1].id, groupID: third.id, revision: revision)
        XCTAssertEqual(controller.draftGroups.map(\.index), [2])
        controller.select(URL(fileURLWithPath: "/Synthetic/Other", isDirectory: true))
        XCTAssertTrue(controller.draftGroups.isEmpty)
        XCTAssertEqual(reads.withLock { $0 }, 2)
    }

    @MainActor
    func testDraftNeverOffersUnverifiedPathsOrPartialCopies() async throws {
        let invalid = SelectedDedupeDisplayGroup(paths: ["../outside", "safe"],
            copies: [.init(aliases: ["../outside"]), .init(aliases: ["safe"])])
        for result in [SelectedDirectoryDedupeResult.completeWithPhysicalCopies([invalid]),
                       .partial([["a", "b"]]), .complete([["a", "b"]])] {
            let controller = SelectedDirectoryDedupeController { _ in result }
            controller.select(URL(fileURLWithPath: "/Synthetic/Review", isDirectory: true))
            controller.requestConfirmation()
            await controller.confirm(try XCTUnwrap(controller.confirmation))?.value
            let id = invalid.copies[0].id
            XCTAssertFalse(controller.canChangeRetention(id, in: invalid))
            if let revision = controller.retentionRevision {
                controller.setRetained(false, copyID: id, groupID: invalid.id, revision: revision)
            }
            XCTAssertTrue(controller.isRetained(id, in: invalid.id))
            XCTAssertTrue(controller.draftGroups.isEmpty)
        }
    }

    @MainActor
    func testBilingualOffscreenHostRendersSizeAndSummaryAndClearsOnDisappear() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let copyA = SelectedDedupePhysicalCopy(aliases: ["A/doc.bin"])
        let copyB = SelectedDedupePhysicalCopy(aliases: ["B/doc.bin"])
        let group = SelectedDedupeDisplayGroup(
            paths: ["A/doc.bin", "B/doc.bin"],
            copies: [copyA, copyB],
            logicalBytes: 2_048
        )
        let unverified = SelectedDedupeDisplayGroup(
            paths: ["Hidden/u1.bin", "Hidden/u2.bin"],
            copies: []
        )
        let summary = SelectedDirectoryDedupeController.RetentionSummary(
            groupCount: 2,
            editableGroupCount: 1,
            physicalCopyCount: 2,
            uncheckedCopyCount: 1
        )

        for english in [false, true] {
            let controller = SelectedDirectoryDedupeController { _ in .completeWithPhysicalCopies([group, unverified]) }
            let root = URL(fileURLWithPath: "/Synthetic/Dedupe", isDirectory: true)
            controller.select(root)
            controller.requestConfirmation()
            await controller.confirm(try XCTUnwrap(controller.confirmation))?.value
            let revision = try XCTUnwrap(controller.retentionRevision)
            controller.setRetained(false, copyID: copyA.id, groupID: group.id, revision: revision)
            XCTAssertEqual(controller.retentionSummary, summary)

            let view = SelectedDirectoryDedupeView(isEnglish: english, controller: controller)
            controller.prefer(Data("A/".utf8), revision: revision)
            XCTAssertEqual(controller.draftGroups.first?.excluded.first?.conflictsWithPreference, true)
            XCTAssertTrue(view.draftTitle(1).contains(english ? "no deletion" : "不删除文件"))
            XCTAssertTrue(view.draftConflictNotice().contains(english ? "only matching copy" : "唯一命中"))
            let summaryLine = view.retentionSummaryText(summary)
            let boundaryLine = view.logicalSizeBoundaryNotice()
            let unknownLine = view.singleCopyLogicalSizeText(unverified.logicalBytes)
            if english {
                XCTAssertTrue(summaryLine.contains("2 duplicate groups (1 previewable)"))
                XCTAssertTrue(summaryLine.contains("2 verified physical copies"))
                XCTAssertTrue(summaryLine.contains("1 unchecked"))
                XCTAssertTrue(boundaryLine.contains("not represent actual disk usage or reclaimable space"))
                XCTAssertEqual(unknownLine, "Single-copy logical size: Unknown")
            } else {
                XCTAssertTrue(summaryLine.contains("共 2 组重复（1 组可预览）"))
                XCTAssertTrue(summaryLine.contains("2 份已核实物理副本"))
                XCTAssertTrue(summaryLine.contains("暂拟不保留 1 份"))
                XCTAssertTrue(boundaryLine.contains("不代表磁盘实际占用或可释放空间"))
                XCTAssertEqual(unknownLine, "单份逻辑大小：未知")
            }

            let host = NSHostingView(rootView: AnyView(view))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)

            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertNil(controller.retentionSummary)
            XCTAssertTrue(controller.draftGroups.isEmpty)
            XCTAssertNil(controller.result)
        }
    }
}
