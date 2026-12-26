import AppKit
import Foundation
import SpaceGuardAI
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class SelectedMapLocalFilterTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/synthetic-map", isDirectory: true)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let sample = "查找文件且至少占用100MiB且最后修改超过30天且最多10条"

    private func entry(_ name: String, _ id: UInt64, _ allocated: Int64 = 200 << 20,
                       type: FileEntryType = .regularFile, age: Int? = 31, observed: Bool = true) -> ScannedEntry {
        let path = name.isEmpty ? root.path : root.path + "/" + name
        let date = age.map { now - Double($0) * 86_400 }
        return ScannedEntry(
            node: .init(name: name.split(separator: "/").last.map(String.init) ?? "root", path: path,
                        identity: .init(volumeID: 1, fileID: id), fileType: type,
                        size: .init(logicalBytes: 300 << 20, allocatedBytes: allocated),
                        timestamps: .init(modifiedAt: date, firstSeenAt: now - 999_999_999),
                        lastSeenAt: observed ? now : now - 1, permissionState: .accessible),
            linkCount: 1, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .unknown
        )
    }

    private func scan(_ nodes: [ScannedEntry], partial: Bool = false) -> ScanResult {
        ScanResult(scanID: nil, rootPath: root.path, rootVolumeID: 1, status: .completed,
                   coverageScope: partial ? .partialWithGaps : .complete,
                   coverageReasons: partial ? [.depthTruncated] : [],
                   startedAt: now, finishedAt: now, entries: [entry("", 1, 0, type: .directory)] + nodes,
                   snapshots: [], gaps: [], totalLogicalBytes: 0, deduplicatedAllocatedBytes: 0,
                   estimatedReclaimableBytes: nil, knownReclaimableBytes: 0, hasUnknownReclaimableItems: false,
                   inaccessibleCount: 0, datalessFileCount: 0, datalessSkippedCount: 0, datalessUnknownCount: 0,
                   volumeBoundaryCount: 0, symlinkSkippedCount: 0, zeroByteFileCount: 0, hardLinkDuplicateCount: 0)
    }

    private func load(_ result: ScanResult, into model: RadarViewModel) async throws {
        let task = try XCTUnwrap(model.acceptSelectedDirectory(root) { _ in { _ in result } })
        await task.value
        XCTAssertNotNil(model.filterScope)
        XCTAssertFalse(model.localFilter.isOpen)
    }

    func testObservedSubtreeAndRelativeSelectionOnly() async throws {
        let model = RadarViewModel()
        let result = scan([entry("folder", 2, 0, type: .directory), entry("folder/large", 3, 100 << 20),
                           entry("folder/sparse", 4, 1), entry("folder/noDate", 5, age: nil),
                           entry("folder/unknown", 6, -1), entry("folder/stale", 7, observed: false),
                           entry("folder/boundary", 8, age: 30), entry("outside", 9),
                           entry("folder/link", 10, type: .symbolicLink)])
        model.loadScanResult(result)
        XCTAssertNil(model.filterScope)
        try await load(result, into: model)
        let filter = model.localFilter
        let folder = try XCTUnwrap(model.rootNode?.children.first(where: \.isDirectory))
        model.drillDown(to: folder.id)
        filter.isOpen = true
        filter.query = sample
        await filter.submit(on: model, now: now)?.value
        guard case let .results(rows, 1, true) = filter.state else { return XCTFail("只能匹配一个已核实文件") }
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.relativePath, "large")
        XCTAssertEqual(row.allocated, 100 << 20)
        XCTAssertEqual(row.logical, 300 << 20)
        model.selectNode(id: nil)
        filter.locate(row.id, on: model)
        XCTAssertEqual(model.selectedNode?.path, "/synthetic-map/folder/large")
        XCTAssertNil(model.lastQuickLookDecision)
        model.navigateUp()
        XCTAssertFalse(filter.isOpen)
        XCTAssertTrue(filter.query.isEmpty)
        model.selectNode(id: nil)
        filter.locate(row.id, on: model)
        XCTAssertNil(model.selectedNode)
        model.loadTree(model.rootNode)
        XCTAssertNil(model.filterScope, "即使拿到同一棵树，非选定目录入口也不能复用")
    }

    func testWhitelistIsWholeAndOnlyAnonymousRecordsReachExecutor() async throws {
        let model = RadarViewModel()
        try await load(scan([entry("sensitive", 2, age: nil)], partial: true), into: model)
        let filter = model.localFilter
        filter.isOpen = true
        for query in ["查找缓存", "查找目录", "查找文件且删除", "find files and open /tmp", "find files and limit 101",
                      "find files and using at least 1MB and delete files", "查找文件且逻辑大小超过10M"] {
            filter.query = query
            XCTAssertNil(filter.submit(on: model))
            guard case .rejected = filter.state else { return XCTFail("应整句拒绝") }
        }
        filter.query = "Find files and using at least 1MiB and limit 10"
        var previous: UUID?
        for _ in 0..<2 {
            await filter.submit(on: model, now: now) { input, snapshot, date in
                XCTAssertEqual(snapshot.records.count, 1)
                XCTAssertEqual(snapshot.records.first?.displayLabel, "")
                XCTAssertNil(snapshot.records.first?.category)
                XCTAssertNil(snapshot.records.first?.modifiedAt)
                XCTAssertEqual(snapshot.coverage, .unknown)
                let engine = NLQueryReadOnlyExecutor(indexProvider: InMemoryNLQueryIndexProvider(snapshot: snapshot), isEnabled: true)
                return await engine.execute(query: input, evaluatedAt: date)
            }?.value
            guard case let .results(rows, 1, true) = filter.state else { return XCTFail("需保留缺口提示") }
            let row = try XCTUnwrap(rows.first)
            XCTAssertNil(row.modified)
            XCTAssertNotEqual(previous, row.id)
            previous = row.id
        }
        filter.query = "find files and using at least 1GiB"
        await filter.submit(on: model, now: now)?.value
        guard case .results(_, 0, true) = filter.state else { return XCTFail("不能宣称完整无匹配") }
    }

    func testAllVisitedNodesCountTowardBudgetAndPageLimits() async throws {
        let model = RadarViewModel()
        let files = (2...102).map { entry("item\($0)", UInt64($0), 1) }
        try await load(scan(files), into: model)
        let filter = model.localFilter
        filter.isOpen = true
        for (query, expected) in [("find files", 20), ("find files and limit 100", 100)] {
            filter.query = query
            await filter.submit(on: model, now: now)?.value
            guard case let .results(rows, 101, false) = filter.state else { return XCTFail("结果应有界") }
            XCTAssertEqual(rows.count, expected)
        }
        let folders = (103...4097).map { entry("dir\($0)", UInt64($0), 0, type: .directory) }
        try await load(scan(files + folders), into: model)
        filter.isOpen = true
        filter.query = "find files"
        await filter.submit(on: model, now: now) { _, _, _ in
            XCTFail("不能截取部分节点后执行")
            return .failure(.indexUnavailable)
        }?.value
        guard case .overBudget = filter.state else { return XCTFail("需要明确预算提示") }
    }

    func testTiesUseStableTraversalBeforeClippingButNeverReuseHitIDs() async throws {
        let model = RadarViewModel()
        let files = (0..<125).map { index in
            entry("folder/file\(index)", UInt64(index + 3), 1 << 20, age: index < 60 ? 10 : nil)
        }
        try await load(scan([entry("folder", 2, type: .directory), entry("folder/largest", 128, 2 << 20, age: 1),
                             entry("folder/small", 129, 1, age: 5)] + files), into: model)
        let filter = model.localFilter
        filter.isOpen = true
        let folder = try XCTUnwrap(model.currentRootNode?.children.first)
        let tied = folder.children.reversed().filter { (3...127).contains($0.identity.fileID) }
        let byDate = tied.filter { $0.timestamps.modifiedAt != nil } + tied.filter { $0.timestamps.modifiedAt == nil }
        let base = "find files and using at least 1MiB"
        var ids: Set<UUID> = []
        var previous: SelectedMapLocalFilter.Row?
        for newest in [false, true] {
            let query = base + (newest ? " and sort by most recently modified" : "")
            let ordered = ["folder/largest"] + (newest ? byDate : tied).map { "folder/file\($0.identity.fileID - 3)" }
            for limit in [20, 100, 20, 100] {
                filter.query = query + (limit == 20 ? "" : " and limit 100")
                await filter.submit(on: model, now: now)?.value
                guard case let .results(rows, 126, false) = filter.state else { return XCTFail("应先筛选再截断") }
                XCTAssertEqual(rows.map(\.relativePath), Array(ordered.prefix(limit)))
                XCTAssertEqual(Set(rows.map(\.id)).count, limit)
                XCTAssertTrue(ids.isDisjoint(with: rows.map(\.id)))
                ids.formUnion(rows.map(\.id))
                if let previous {
                    XCTAssertNil(filter.destination(for: previous, on: model))
                    model.selectNode(id: nil)
                    filter.locate(previous.id, on: model)
                    XCTAssertNil(model.selectedNode)
                }
                let current = try XCTUnwrap(rows.first)
                XCTAssertNotNil(filter.destination(for: current, on: model))
                previous = current
            }
        }
    }

    func testLateCompletionAfterChangeCloseNavigationOrReplacementIsDiscarded() async throws {
        let model = RadarViewModel()
        let result = scan([entry("folder", 2, 0, type: .directory), entry("folder/file", 3)])
        let filter = model.localFilter
        for action in 0..<4 {
            try await load(result, into: model)
            filter.isOpen = true
            filter.query = "find files"
            let (entered, signal) = AsyncStream<Void>.makeStream()
            let (pause, release) = AsyncStream<Void>.makeStream()
            let task = try XCTUnwrap(filter.submit(on: model) { _, _, _ in
                signal.yield()
                for await _ in pause { break }
                return .success(.emptyNoStoredData)
            })
            var iterator = entered.makeAsyncIterator()
            _ = await iterator.next()
            switch action {
            case 0: filter.query = sample
            case 1: filter.close()
            case 2: model.drillDown(to: try XCTUnwrap(model.rootNode?.children.first?.id))
            default: try await load(result, into: model)
            }
            release.finish()
            signal.finish()
            await task.value
            XCTAssertTrue(task.isCancelled)
            guard case .idle = filter.state else { return XCTFail("迟到结果不应发布") }
        }
    }

    private func hits(_ model: RadarViewModel) async throws -> [SelectedMapLocalFilter.Row] {
        let filter = model.localFilter
        filter.isOpen = true
        filter.query = "find files"
        await filter.submit(on: model, now: now)?.value
        guard case let .results(rows, _, _) = filter.state else { XCTFail("未产生筛选结果"); return [] }
        return rows
    }

    func testRevealNestedHitFromSubtreeAndRejectStaleOrChangedActions() async throws {
        let model = RadarViewModel()
        let fixture = scan([entry("A", 2, type: .directory), entry("A/B", 3, type: .directory),
                            entry("A/B/é.mov", 4), entry("A/direct", 5), entry("other", 6)])
        try await load(fixture, into: model)
        let initial = try await hits(model)
        let first = try XCTUnwrap(initial.first { $0.relativePath == "A/B/é.mov" })
        let folder = try XCTUnwrap(model.currentRootNode?.children.first(where: \.isDirectory))
        model.drillDown(to: folder.id)
        let local = try await hits(model)
        let direct = try XCTUnwrap(local.first { $0.relativePath == "direct" })
        let nested = try XCTUnwrap(local.first { $0.relativePath == "B/é.mov" })
        model.localFilter.locate(direct.id, on: model)
        let changed = SelectedMapLocalFilter.Row(
            id: nested.id, nodeID: nested.nodeID, identity: nested.identity, relativePath: "B/e\u{301}.mov",
            logical: nested.logical, allocated: nested.allocated, modified: nested.modified
        )
        for invalid in [first, direct, changed] {
            XCTAssertNil(model.localFilter.destination(for: invalid, on: model))
            model.revealFilterHit(invalid)
            XCTAssertEqual(model.selectedNodeID, direct.nodeID)
            XCTAssertEqual(model.currentRootNode?.id, folder.id)
            XCTAssertTrue(model.localFilter.isOpen)
        }
        model.revealFilterHit(nested)
        XCTAssertEqual(model.breadcrumbStack.map(\.identity.fileID), [1, 2, 3])
        XCTAssertEqual(model.selectedNode?.identity.fileID, 4)
        XCTAssertFalse(model.localFilter.isOpen)
        XCTAssertTrue(model.localFilter.query.isEmpty)
        XCTAssertNil(model.lastQuickLookDecision)
        model.navigateToBreadcrumb(nodeID: folder.id)
        XCTAssertEqual(model.currentDepth, 1)
        try await load(fixture, into: model)
        _ = try await hits(model)
        let before = model.selectedNodeID
        model.revealFilterHit(first)
        XCTAssertEqual(model.currentDepth, 0)
        XCTAssertEqual(model.selectedNodeID, before)
        XCTAssertTrue(model.localFilter.isOpen)
    }

    func testRevealCollapsedZeroByteFileSynchronizesOutlineAndInspectorInBothLanguages() async throws {
        _ = NSApplication.shared
        // 离屏布局不会保证 SwiftUI 的模型更新已交给 AppKit，显式推进一次主循环。
        func flushMapUpdates(_ window: NSWindow) {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            window.layoutIfNeeded()
        }
        func outline(in view: NSView) -> NSOutlineView? {
            if let tree = view as? NSOutlineView { return tree }
            for child in view.subviews {
                if let tree = outline(in: child) { return tree }
            }
            return nil
        }
        for english in [true, false] {
            let model = RadarViewModel()
            try await load(scan([entry("A", 2, type: .directory), entry("A/B", 3, type: .directory),
                                 entry("A/B/video.mov", 4, 0), entry("A/B/larger", 5),
                                 entry("C", 6, type: .directory), entry("C/video.mov", 7)]), into: model)
            let localization = LocalizationController(
                store: InMemoryLanguagePreferenceStore(initial: english ? .en : .zhHans), catalog: LocalizedCatalog.load()
            )
            let view = SpaceRadarMapView(viewModel: model, localization: localization, mode: .selectedDirectory)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 820),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            flushMapUpdates(window)
            let rows = try await hits(model)
            let hit = try XCTUnwrap(rows.first { $0.relativePath == "A/B/video.mov" })
            XCTAssertEqual(SelectedMapLocalFilterView(model: model, isEnglish: english).revealTitle,
                           english ? "Locate on map" : "在地图中定位")
            model.localFilter.locate(hit.id, on: model)
            flushMapUpdates(window)
            XCTAssertEqual(model.currentDepth, 0)
            XCTAssertTrue(model.localFilter.isOpen)
            XCTAssertEqual(model.selectedNodeID, hit.nodeID)
            model.revealFilterHit(hit)
            flushMapUpdates(window)
            let tree = try XCTUnwrap(outline(in: host))
            XCTAssertGreaterThanOrEqual(tree.selectedRow, 0)
            let selected = try XCTUnwrap(tree.item(atRow: tree.selectedRow) as? RadarOutlineRowItem)
            XCTAssertEqual(selected.node.identity.fileID, 4)
            XCTAssertEqual(selected.node.id, hit.nodeID)
            XCTAssertEqual(model.selectedNodeID, hit.nodeID)
            XCTAssertEqual(model.currentRootNode?.identity.fileID, 3)
            XCTAssertEqual(view.evidenceInspector(for: model.selectedNode).selectedNode?.id, selected.node.id)
            XCTAssertEqual(model.selectedNode?.size.allocatedBytes, 0)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            model.navigateUp()
            XCTAssertEqual(model.currentRootNode?.identity.fileID, 2)
        }
    }

    func testSelectedMapBilingualHostAndDeparture() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for english in [false, true] {
            let model = RadarViewModel()
            try await load(scan([entry("file", 2)]), into: model)
            let localization = LocalizationController(
                store: InMemoryLanguagePreferenceStore(initial: english ? .en : .zhHans), catalog: LocalizedCatalog.load()
            )
            let view = SpaceRadarMapView(viewModel: model, localization: localization, mode: .selectedDirectory)
            let host = NSHostingView(rootView: AnyView(view))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            model.localFilter.isOpen = true
            model.localFilter.query = sample
            await model.localFilter.submit(on: model, now: now)?.value
            host.layoutSubtreeIfNeeded()
            guard case .results(_, 1, false) = model.localFilter.state else { return XCTFail("真实地图宿主无结果") }
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertFalse(model.localFilter.isOpen)
            XCTAssertTrue(model.localFilter.query.isEmpty)
        }
    }
}
