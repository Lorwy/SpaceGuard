import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import SpaceGuardCore
import SpaceGuardDedupe
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class DuplicatesFlowTests: XCTestCase {
    func testRealDuplicatesViewCanMountToAnInvisibleWindow() async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 1100, height: 820)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let model = DuplicatesViewModel(report: sampleReport(), homeDirectory: "/VirtualDedupeWindow68")
        let component = DuplicatesView(viewModel: model)
        let hosted = NSHostingView(rootView: component)
        window.contentView = hosted
        window.layoutIfNeeded()
        hosted.layoutSubtreeIfNeeded()

        XCTAssertTrue(hosted.window === window)
        XCTAssertGreaterThan(hosted.bounds.width, 0)
        XCTAssertGreaterThan(hosted.bounds.height, 0)
        XCTAssertEqual(model.duplicateGroupCount, 2)
        XCTAssertEqual(component.legacyCoverageNotice, "旧报告未提供完整范围证据。")
        XCTAssertTrue(component.showsFullReportControls)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        XCTAssertFalse(window.isVisible, "测试窗口不得出现在用户桌面")
        XCTAssertFalse(window.isKeyWindow)
        // 这里只验证真实视图落到进程内 AppKit 窗口，不把隐藏窗口的模型状态当作点击。
    }

    func testNonemptyLegacyReportDisclosesUnverifiedCoverageWithoutChangingRetention() throws {
        let report = sampleReport()
        let model = DuplicatesViewModel(report: report, homeDirectory: "/VirtualDedupeCoverage")
        let chinese = DuplicatesView(viewModel: model, isEnglish: false)
        let english = DuplicatesView(viewModel: model, isEnglish: true)
        XCTAssertEqual(chinese.legacyCoverageNotice, "旧报告未提供完整范围证据。")
        XCTAssertEqual(english.legacyCoverageNotice, "This legacy report does not establish complete coverage.")
        XCTAssertTrue(chinese.showsFullReportControls)
        XCTAssertEqual(model.groups, report.groups)
        let group = try XCTUnwrap(model.groups.first)
        let copy = try XCTUnwrap(group.clusters.last)
        XCTAssertTrue(model.canSelectForRemoval(clusterID: copy.identity, in: group.id))
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)

        model.applyBatchOutcome(.complete(report))
        XCTAssertNil(chinese.legacyCoverageNotice)
        XCTAssertNil(english.legacyCoverageNotice)
        XCTAssertTrue(chinese.showsFullReportControls)
        XCTAssertEqual(model.groups, report.groups)

        model.applyBatchOutcome(.cancelled)
        XCTAssertNil(english.legacyCoverageNotice)
        XCTAssertFalse(english.showsFullReportControls)
    }

    func testViewModelMaintainsARetainedPhysicalItemInEachGroupAcrossStrategyChanges() async throws {
        let report = sampleReport()
        let model = DuplicatesViewModel(report: report, homeDirectory: "/VirtualDedupeWindow68")
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)

        for group in model.groups {
            let first = try XCTUnwrap(group.clusters.first)
            let second = try XCTUnwrap(group.clusters.last)
            XCTAssertTrue(model.canSelectForRemoval(clusterID: second.identity, in: group.id))
            model.toggleRemovalSelection(clusterID: second.identity, in: group.id)
            XCTAssertTrue(model.isSelectedForRemoval(second.identity, in: group.id))
            XCTAssertFalse(model.canSelectForRemoval(clusterID: first.identity, in: group.id))
            model.toggleRemovalSelection(clusterID: first.identity, in: group.id)
            XCTAssertFalse(model.isSelectedForRemoval(first.identity, in: group.id))
        }

        model.strategyOption = .newestModified
        for group in model.groups {
            XCTAssertEqual(model.decisions[group.id]?.selectedRemovalClusterIDs.count, 1)
            let latest = try XCTUnwrap(group.clusters.last)
            XCTAssertTrue(model.isSuggestedRetainedCluster(latest.identity, in: group.id))
        }

        let firstGroup = try XCTUnwrap(model.groups.first)
        let first = try XCTUnwrap(firstGroup.clusters.first)
        let second = try XCTUnwrap(firstGroup.clusters.last)
        model.toggleRemovalSelection(clusterID: second.identity, in: firstGroup.id)
        XCTAssertTrue(model.canSelectForRemoval(clusterID: first.identity, in: firstGroup.id))
        model.toggleRemovalSelection(clusterID: first.identity, in: firstGroup.id)
        XCTAssertEqual(model.selectedRemovalClusterCount, 2)
        XCTAssertFalse(model.canSelectForRemoval(clusterID: second.identity, in: firstGroup.id))

        model.loadReport(report)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
    }

    func testBoundedBatchCoverageTextDistinguishesCompleteZeroAndUnavailableOutcomes() async throws {
        let model = DuplicatesViewModel(homeDirectory: "/VirtualDedupeWindow121")
        let view = DuplicatesView(viewModel: model, isEnglish: true)
        XCTAssertEqual(view.coverageTitle, "Analysis has not started")
        let entries = [syntheticEntry(1, bytes: 64), syntheticEntry(2, bytes: 128)]
        let ready = DedupePipelineActor(contentReader: SyntheticReader())
        let complete = await ready.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        model.applyBatchOutcome(complete)
        XCTAssertEqual(view.coverageTitle, "No duplicate groups in this completed batch")
        XCTAssertEqual(model.report?.groups.count, 0)
        XCTAssertTrue(view.showsFullReportControls)

        let legacy = try XCTUnwrap(model.report)
        model.loadReport(legacy)
        XCTAssertEqual(view.coverageTitle, "No duplicate groups were reported")
        XCTAssertFalse(view.showsFullReportControls)

        let partial = await ready.runBoundedBatch(entries: entries, coverage: .incompleteOrUnverifiedSelection)
        model.applyBatchOutcome(partial)
        XCTAssertEqual(view.coverageTitle, "Coverage is partial; the complete result is unknown")
        XCTAssertNil(model.report)
        XCTAssertNil(model.totalEstimatedReclaimableBytes)
        XCTAssertNil(model.selectedEstimatedReclaimableBytes)

        let countOver = await ready.runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection, budget: .init(candidateLimit: 1)
        )
        model.applyBatchOutcome(countOver)
        XCTAssertEqual(view.coverageTitle, "Candidate count exceeds the batch budget")
        let bytesOver = await ready.runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection, budget: .init(logicalByteLimit: 191)
        )
        model.applyBatchOutcome(bytesOver)
        XCTAssertEqual(view.coverageTitle, "Total candidate size exceeds the batch budget")

        let disabled = await DedupePipelineActor().runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        model.applyBatchOutcome(disabled)
        XCTAssertEqual(view.coverageTitle, "Authorized reading is unavailable")
        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ready.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        }.value
        model.applyBatchOutcome(cancelled)
        XCTAssertEqual(view.coverageTitle, "Analysis cancelled")
        XCTAssertNil(model.report)
        XCTAssertTrue(model.groups.isEmpty)
    }

    func testPartialBatchMountsReadOnlyAndClearsLegacySelections() async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 950, height: 700)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let report = sampleReport()
        let model = DuplicatesViewModel(report: report, photoHarborHintThreshold: 1, homeDirectory: "/VirtualDedupeWindow121")
        let group = try XCTUnwrap(model.groups.first)
        let cluster = try XCTUnwrap(group.clusters.first)
        model.toggleRemovalSelection(clusterID: cluster.identity, in: group.id)
        XCTAssertEqual(model.selectedRemovalClusterCount, 1)
        let component = DuplicatesView(viewModel: model, isEnglish: false)
        let hosted = NSHostingView(rootView: component)
        window.contentView = hosted
        window.layoutIfNeeded()

        let entries = [syntheticEntry(90, bytes: 64), syntheticEntry(91, bytes: 64)]
        let ready = DedupePipelineActor(contentReader: SyntheticReader())
        let partial = await ready.runBoundedBatch(entries: entries, coverage: .incompleteOrUnverifiedSelection)
        model.applyBatchOutcome(partial)
        window.layoutIfNeeded()
        hosted.layoutSubtreeIfNeeded()
        XCTAssertTrue(hosted.window === window)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertEqual(component.coverageTitle, "仅部分覆盖，完整结果未知")
        XCTAssertFalse(component.showsFullReportControls)
        guard case let .partial(groups, reasons) = model.batchDisplay else {
            return XCTFail("该合成批次应保留观察组但不允许操作")
        }
        let observed = try XCTUnwrap(groups.first)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(observed.paths, entries.map(\.path))
        XCTAssertEqual(reasons, [.upstreamIncompleteOrUnverified])
        XCTAssertFalse(model.batchDisplay.allowsRetentionControls)
        XCTAssertFalse(model.shouldShowPhotoHarborHint)
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertTrue(model.expandedGroupIDs.isEmpty)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        XCTAssertNil(model.totalEstimatedReclaimableBytes)
        XCTAssertFalse(model.canSelectForRemoval(clusterID: cluster.identity, in: group.id))
        model.strategyOption = .newestModified
        model.toggleRemovalSelection(clusterID: cluster.identity, in: group.id)
        XCTAssertTrue(model.decisions.isEmpty)

        let complete = await ready.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        model.applyBatchOutcome(complete)
        let completeGroup = try XCTUnwrap(model.groups.first)
        let first = try XCTUnwrap(completeGroup.clusters.first)
        let second = try XCTUnwrap(completeGroup.clusters.last)
        XCTAssertTrue(model.batchDisplay.allowsRetentionControls)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        model.toggleRemovalSelection(clusterID: first.identity, in: completeGroup.id)
        model.toggleRemovalSelection(clusterID: second.identity, in: completeGroup.id)
        XCTAssertEqual(model.selectedRemovalClusterCount, 1)
        XCTAssertFalse(model.canSelectForRemoval(clusterID: second.identity, in: completeGroup.id))
        model.applyBatchOutcome(.cancelled)
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertTrue(model.expandedGroupIDs.isEmpty)
    }

    func testRealAPFSFixtureDrivesDuplicatesViewRetentionInOffscreenAXWindow() async throws {
        let app = NSApplication.shared
        if !app.isRunning {
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
        }
        let tempBase = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = tempBase.appendingPathComponent("spaceguard-dedupe68-ax-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let bytesA = Data(repeating: 0x41, count: 8_192)
        let bytesB = Data(repeating: 0x42, count: 8_192)
        let originalURL = root.appendingPathComponent("01-original.bin")
        let aliasURL = root.appendingPathComponent("02-alias.bin")
        let copyURL = root.appendingPathComponent("03-independent-copy.bin")
        let diffURL = root.appendingPathComponent("04-different-content.bin")

        try bytesA.write(to: originalURL, options: .withoutOverwriting)
        try FileManager.default.linkItem(at: originalURL, to: aliasURL)
        try bytesA.write(to: copyURL, options: .withoutOverwriting)
        try bytesB.write(to: diffURL, options: .withoutOverwriting)

        let entries = try [originalURL, aliasURL, copyURL, diffURL].map { try Self.localSnapshot(of: $0, in: root) }
        XCTAssertEqual(entries[0].identity, entries[1].identity)
        XCTAssertEqual(entries.map(\.linkCount), [2, 2, 1, 1])
        XCTAssertEqual(Set(entries.map(\.identity)).count, 3)

        let reader = LocalScopedDedupeReader(allowedRoot: root, registered: entries)
        let pipeline = DedupePipelineActor(
            contentReader: reader,
            denylist: HardcodedDenylist(homeDirectory: root.path + "/synthetic-home"),
            sampleByteCount: 4_096,
            streamChunkSize: 2_048
        )
        let outcome = await pipeline.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        guard case let .complete(report) = outcome else {
            return XCTFail("正常隔离临时夹具应产出完整重复分析结果，实际：\(outcome)")
        }
        XCTAssertEqual(report.stage4ConfirmedGroupCount, 1)
        let confirmedGroup = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(confirmedGroup.clusters.count, 2)
        let hardLinkCluster = try XCTUnwrap(confirmedGroup.clusters.first { $0.identity == entries[0].identity })
        XCTAssertEqual(hardLinkCluster.paths.sorted(), [originalURL.path, aliasURL.path].sorted())

        // 挂载至离屏透明非激活实窗，绝不抢焦点或出现在用户桌面
        let windowTitle = "SpaceGuard-Dedupe68-\(UUID().uuidString)"
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1_100, height: 820),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = windowTitle
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let model = DuplicatesViewModel(homeDirectory: root.path + "/synthetic-home")
        model.applyBatchOutcome(outcome)
        let hosted = NSHostingView(rootView: DuplicatesView(viewModel: model, isEnglish: false))
        window.contentView = hosted
        window.layoutIfNeeded()
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        hosted.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        Self.pumpRunLoop(seconds: 0.08)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertFalse(window.isMainWindow)

        // 1. 定位本进程窗口：applyReport 默认展开前 5 组，因此初始可见 2 个实体复选框
        let axWindow = try XCTUnwrap(
            Self.waitForAXValue(timeoutSeconds: 2.0) { Self.findSelfProcessWindow(titled: windowTitle) },
            "未能在当前进程 AX 树中定位到离屏 DuplicatesView 窗口"
        )
        XCTAssertNotNil(
            Self.waitForCheckboxes(in: axWindow) { $0.count == 2 },
            "默认展开的重复组应在 AX 树中呈现 2 个物理实体复选框"
        )

        // 2. 点击分组折叠/展开按钮，验证收起后复选框消失、再次展开后恢复 2 个实体复选框
        let groupToggleButton = try XCTUnwrap(
            Self.waitForAXValue(timeoutSeconds: 2.0) {
                Self.collectAXElements(in: axWindow, role: kAXButtonRole as String).first { element in
                    let desc = Self.axCombinedLabel(of: element)
                    return desc.contains("01-original.bin") || desc.contains("2 个物理实体")
                } ?? Self.collectAXElements(in: axWindow, role: kAXButtonRole as String).first
            },
            "未能在 DuplicatesView AX 树中定位到分组展开按钮"
        )
        XCTAssertEqual(AXUIElementPerformAction(groupToggleButton, kAXPressAction as CFString), .success)
        XCTAssertNotNil(
            Self.waitForCheckboxes(in: axWindow) { $0.isEmpty },
            "折叠重复组后 AX 树中不应再保留实体复选框"
        )
        XCTAssertEqual(AXUIElementPerformAction(groupToggleButton, kAXPressAction as CFString), .success)
        let initialCheckboxes = try XCTUnwrap(
            Self.waitForCheckboxes(in: axWindow) { boxes in
                model.expandedGroupIDs.count == 1 && boxes.count == 2
            },
            "展开重复组后应在 AX 树中呈现 2 个物理实体复选框"
        )
        XCTAssertEqual(Self.readAXBool(initialCheckboxes[0], attribute: kAXEnabledAttribute as String), .success(true))
        XCTAssertEqual(Self.readAXCheckboxState(initialCheckboxes[0]), .success(false))
        XCTAssertEqual(Self.readAXBool(initialCheckboxes[1], attribute: kAXEnabledAttribute as String), .success(true))
        XCTAssertEqual(Self.readAXCheckboxState(initialCheckboxes[1]), .success(false))
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)

        // 3. 勾选第 1 个实体 -> 第 2 个实体必须在实窗 AX 树中被禁用（每组至少保留 1 个实体）
        XCTAssertEqual(AXUIElementPerformAction(initialCheckboxes[0], kAXPressAction as CFString), .success)
        let afterFirstSelect = try XCTUnwrap(
            Self.waitForCheckboxes(in: axWindow) { boxes in
                boxes.count == 2
                    && model.selectedRemovalClusterCount == 1
                    && Self.readAXCheckboxState(boxes[0]) == .success(true)
                    && Self.readAXBool(boxes[1], attribute: kAXEnabledAttribute as String) == .success(false)
            },
            "勾选第 1 个实体后，第 2 个实体在 AX 树中应被禁用"
        )
        XCTAssertEqual(Self.readAXBool(afterFirstSelect[0], attribute: kAXEnabledAttribute as String), .success(true))
        XCTAssertEqual(Self.readAXCheckboxState(afterFirstSelect[1]), .success(false))

        // 4. 取消勾选第 1 个实体 -> 两个复选框均恢复可选
        XCTAssertEqual(AXUIElementPerformAction(afterFirstSelect[0], kAXPressAction as CFString), .success)
        let afterUnselect = try XCTUnwrap(
            Self.waitForCheckboxes(in: axWindow) { boxes in
                boxes.count == 2
                    && model.selectedRemovalClusterCount == 0
                    && Self.readAXBool(boxes[0], attribute: kAXEnabledAttribute as String) == .success(true)
                    && Self.readAXBool(boxes[1], attribute: kAXEnabledAttribute as String) == .success(true)
            },
            "取消勾选后两个复选框应恢复启用且未勾选"
        )
        XCTAssertEqual(Self.readAXCheckboxState(afterUnselect[0]), .success(false))
        XCTAssertEqual(Self.readAXCheckboxState(afterUnselect[1]), .success(false))

        // 5. 勾选第 2 个实体 -> 第 1 个实体在实窗 AX 树中被禁用
        XCTAssertEqual(AXUIElementPerformAction(afterUnselect[1], kAXPressAction as CFString), .success)
        let afterSecondSelect = try XCTUnwrap(
            Self.waitForCheckboxes(in: axWindow) { boxes in
                boxes.count == 2
                    && model.selectedRemovalClusterCount == 1
                    && Self.readAXCheckboxState(boxes[1]) == .success(true)
                    && Self.readAXBool(boxes[0], attribute: kAXEnabledAttribute as String) == .success(false)
            },
            "勾选第 2 个实体后，第 1 个实体在 AX 树中应被禁用"
        )
        XCTAssertEqual(Self.readAXCheckboxState(afterSecondSelect[0]), .success(false))

        // 6. 切换为部分覆盖批次 -> AX 树移除全部复选框并清空选择
        let partialOutcome = await pipeline.runBoundedBatch(entries: entries, coverage: .incompleteOrUnverifiedSelection)
        model.applyBatchOutcome(partialOutcome)
        let cleared = Self.waitForAXValue(timeoutSeconds: 2.0) {
            Self.collectAXElements(in: axWindow, role: kAXCheckBoxRole as String).isEmpty ? true : nil
        }
        XCTAssertEqual(cleared, true)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        XCTAssertTrue(model.decisions.isEmpty)

        // 7. 零删除验证：所有原始临时对照文件完整且字节未变化
        for (url, expected) in [(originalURL, bytesA), (aliasURL, bytesA), (copyURL, bytesA), (diffURL, bytesB)] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(try Data(contentsOf: url), expected)
        }
    }

    func testDedupeAXReadFailureIsNotTreatedAsDisabledOrUnchecked() {
        let invalidHandle = AXUIElementCreateApplication(0)
        guard case .failure = Self.readAXBool(invalidHandle, attribute: kAXEnabledAttribute as String) else {
            return XCTFail("无效 AX 句柄读取 enabled 必须返回 failure，绝不得默认成 false")
        }
        guard case .failure = Self.readAXCheckboxState(invalidHandle) else {
            return XCTFail("无效 AX 句柄读取 checkbox 值必须返回 failure，绝不得默认成 false")
        }
    }

    // MARK: - 隔离 APFS 夹具与本进程 AX 树严格辅助

    private enum DedupeAXFailure: Error, Equatable {
        case attributeUnavailable(String)
        case unexpectedType(String)
    }

    private struct LocalScopedDedupeReader: DedupeContentReading {
        let allowedRoot: URL
        let registered: [String: DedupeCandidateEntry]

        init(allowedRoot: URL, registered: [DedupeCandidateEntry]) {
            self.allowedRoot = allowedRoot
            self.registered = Dictionary(uniqueKeysWithValues: registered.map { ($0.path, $0) })
        }

        func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
            let data = try loadVerifiedBytes(for: entry)
            let head = data.prefix(sampleByteCount)
            let tail = data.count > sampleByteCount * 2 ? data.suffix(sampleByteCount) : data.dropFirst(head.count)
            return Self.hex(SHA256.hash(data: Data(head) + Data(tail)))
        }

        func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
            let data = try loadVerifiedBytes(for: entry)
            return Self.hex(SHA256.hash(data: data))
        }

        private func loadVerifiedBytes(for entry: DedupeCandidateEntry) throws -> Data {
            let url = URL(fileURLWithPath: entry.path)
            guard url.deletingLastPathComponent().path == allowedRoot.path,
                  registered[entry.path]?.identity == entry.identity else {
                throw SpaceGuardError.invalidPath(path: entry.path, reason: "仅允许读取本测试目录内已登记文件")
            }
            return try Data(contentsOf: url)
        }

        private static func hex(_ digest: SHA256.Digest) -> String {
            digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func localSnapshot(of file: URL, in root: URL) throws -> DedupeCandidateEntry {
        guard file.deletingLastPathComponent().path == root.path else {
            throw SpaceGuardError.invalidPath(path: file.path, reason: "夹具越界")
        }
        var info = stat()
        guard Darwin.lstat(file.path, &info) == 0 else {
            throw SpaceGuardError.systemCallFailed(operation: "lstat", path: file.path, errnoCode: errno)
        }
        return DedupeCandidateEntry(
            identity: FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino)),
            path: file.path,
            resolvedPath: file.path,
            entryType: .regularFile,
            logicalBytes: info.st_size,
            allocatedBytes: info.st_blocks * 512,
            permissionState: .accessible,
            datalessState: .local,
            modifiedAt: Date(
                timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                    + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
            ),
            linkCount: UInt64(info.st_nlink),
            cloneStatus: .exclusive
        )
    }

    private static func findSelfProcessWindow(titled title: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(getpid())
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windows = rawWindows as? [AXUIElement] else {
            return nil
        }
        return windows.first { element in
            var rawTitle: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &rawTitle) == .success,
                  let elementTitle = rawTitle as? String else {
                return false
            }
            return elementTitle == title
        }
    }

    private static func collectAXElements(in root: AXUIElement, role: String) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var stack: [AXUIElement] = [root]
        while let current = stack.popLast() {
            var rawRole: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &rawRole) == .success,
               let currentRole = rawRole as? String,
               currentRole == role {
                found.append(current)
            }
            var rawChildren: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &rawChildren) == .success,
               let children = rawChildren as? [AXUIElement] {
                stack.append(contentsOf: children)
            }
        }
        return found.sorted { lhs, rhs in
            let ly = axOriginY(lhs) ?? 0
            let ry = axOriginY(rhs) ?? 0
            return ly < ry
        }
    }

    private static func axOriginY(_ element: AXUIElement) -> CGFloat? {
        var rawPos: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &rawPos) == .success,
              let axValue = rawPos,
              CFGetTypeID(axValue) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue as! AXValue, .cgPoint, &point) else {
            return nil
        }
        return point.y
    }

    private static func axCombinedLabel(of element: AXUIElement) -> String {
        var parts: [String] = []
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
               let text = raw as? String, !text.isEmpty {
                parts.append(text)
            }
        }
        return parts.joined(separator: " ")
    }

    private static func readAXBool(_ element: AXUIElement, attribute: String) -> Result<Bool, DedupeAXFailure> {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let value = raw else {
            return .failure(.attributeUnavailable(attribute))
        }
        if let boolValue = value as? Bool {
            return .success(boolValue)
        }
        if let number = value as? NSNumber {
            return .success(number.intValue != 0)
        }
        return .failure(.unexpectedType(attribute))
    }

    private static func readAXCheckboxState(_ element: AXUIElement) -> Result<Bool, DedupeAXFailure> {
        readAXBool(element, attribute: kAXValueAttribute as String)
    }

    private static func pumpRunLoop(seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func waitForCheckboxes(
        in window: AXUIElement,
        timeoutSeconds: TimeInterval = 2.0,
        condition: ([AXUIElement]) -> Bool
    ) -> [AXUIElement]? {
        waitForAXValue(timeoutSeconds: timeoutSeconds) {
            let boxes = collectAXElements(in: window, role: kAXCheckBoxRole as String)
            return condition(boxes) ? boxes : nil
        }
    }

    private static func waitForAXValue<T>(
        timeoutSeconds: TimeInterval,
        predicate: () -> T?
    ) -> T? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let value = predicate() {
                return value
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private func syntheticEntry(_ id: UInt64, bytes: Int64) -> DedupeCandidateEntry {
        let path = "/VirtualDedupeWindow121/copy-\(id).mp4"
        return DedupeCandidateEntry(
            identity: .init(volumeID: 12, fileID: id), path: path, resolvedPath: path,
            entryType: .regularFile, logicalBytes: bytes, allocatedBytes: bytes, permissionState: .accessible,
            datalessState: .local, modifiedAt: Date(timeIntervalSince1970: 1_750_000_000),
            linkCount: 1, cloneStatus: .exclusive
        )
    }

    private struct SyntheticReader: DedupeContentReading {
        func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String { "same-prehash" }
        func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String { String(repeating: "f", count: 64) }
    }

    private func sampleReport() -> DedupePipelineReport {
        DedupePipelineReport(
            groups: [group(hash: "one", initialID: 10), group(hash: "two", initialID: 20)],
            skippedEntries: [], stage1CandidateCount: 4, stage2BucketCount: 1,
            stage2ClusterCount: 1, stage3PreHashBucketCount: 2, stage4ConfirmedGroupCount: 2,
            hardLinkOnlyCollapsedCount: 0, totalObservedDuplicateAllocatedBytes: 8192,
            totalEstimatedReclaimableBytes: nil
        )
    }

    private func group(hash: String, initialID: UInt64) -> DuplicateGroup {
        let clusters = (0..<2).map { ordinal in
            let path = "/VirtualDedupeWindow68/\(hash)/copy-\(ordinal).bin"
            return HardLinkCluster(
                identity: FileIdentity(volumeID: 68, fileID: initialID + UInt64(ordinal)), paths: [path],
                resolvedPaths: [path], logicalBytes: 2048, allocatedBytes: 4096,
                modifiedAt: Date(timeIntervalSince1970: Double(ordinal)), linkCount: 1
            )
        }
        return DuplicateGroup(
            sha256Hex: hash, logicalBytes: 2048, clusters: clusters,
            observedDuplicateAllocatedBytes: 4096, estimatedReclaimableBytes: nil
        )
    }
}
