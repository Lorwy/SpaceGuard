import AppKit
import CoreGraphics
import Darwin
import Foundation
import Quartz
import SwiftUI
import XCTest
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage

/// 全盘空间地图（Treemap 布局、下钻/面包屑、Quick Look 安全门禁、四时间与双口径展示）单元测试。
final class RadarLayoutTests: XCTestCase {
    // MARK: - 合成测试数据构造辅助

    private func makeFileNode(
        id: String,
        name: String,
        path: String,
        allocatedBytes: Int64,
        logicalBytes: Int64? = nil,
        estimatedReclaimableBytes: Int64? = nil,
        entryType: FileEntryType = .regularFile,
        permissionState: PermissionState = .accessible,
        datalessState: DatalessState = .local,
        cloneStatus: CloneShareStatus = .exclusive,
        isResolvedFileURLConfirmed: Bool = true,
        timestamps: TimestampSet = TimestampSet(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            modifiedAt: Date(timeIntervalSince1970: 1_700_001_000),
            accessedAt: Date(timeIntervalSince1970: 1_700_002_000),
            firstSeenAt: Date(timeIntervalSince1970: 1_700_003_000)
        ),
        children: [RadarTreeNode] = []
    ) -> RadarTreeNode {
        RadarTreeNode(
            id: id,
            identity: FileIdentity(volumeID: 1, fileID: UInt64(abs(id.hashValue) + 1)),
            name: name,
            path: path,
            entryType: entryType,
            size: SizeMetrics(
                logicalBytes: logicalBytes ?? allocatedBytes,
                allocatedBytes: allocatedBytes,
                estimatedReclaimableBytes: estimatedReclaimableBytes
            ),
            timestamps: timestamps,
            permissionState: permissionState,
            datalessState: datalessState,
            cloneStatus: cloneStatus,
            isResolvedFileURLConfirmed: isResolvedFileURLConfirmed,
            children: children
        )
    }

    private func makeSyntheticTree() -> RadarTreeNode {
        let deepFile = makeFileNode(
            id: "deep-file",
            name: "archive.tar.zst",
            path: "/Users/test/Projects/Build/archive.tar.zst",
            allocatedBytes: 300_000
        )
        let buildDir = makeFileNode(
            id: "build-dir",
            name: "Build",
            path: "/Users/test/Projects/Build",
            allocatedBytes: 300_000,
            entryType: .directory,
            children: [deepFile]
        )
        let projectsDir = makeFileNode(
            id: "projects-dir",
            name: "Projects",
            path: "/Users/test/Projects",
            allocatedBytes: 600_000,
            entryType: .directory,
            children: [
                buildDir,
                makeFileNode(
                    id: "video-file",
                    name: "demo.mov",
                    path: "/Users/test/Projects/demo.mov",
                    allocatedBytes: 300_000
                )
            ]
        )
        let cacheFile = makeFileNode(
            id: "cache-file",
            name: "cache.db",
            path: "/Users/test/cache.db",
            allocatedBytes: 400_000
        )
        return makeFileNode(
            id: "root",
            name: "test",
            path: "/Users/test",
            allocatedBytes: 1_000_000,
            entryType: .directory,
            children: [projectsDir, cacheFile]
        )
    }

    // MARK: - 1. Treemap 布局计算测试

    func testTreemapLayoutConservesAreaProportionalityAndAvoidsOverlap() {
        let nodes = [
            makeFileNode(id: "a", name: "A", path: "/a", allocatedBytes: 600),
            makeFileNode(id: "b", name: "B", path: "/b", allocatedBytes: 300),
            makeFileNode(id: "c", name: "C", path: "/c", allocatedBytes: 100),
            makeFileNode(id: "zero", name: "Zero", path: "/zero", allocatedBytes: 0)
        ]
        let bounds = CGRect(x: 10, y: 20, width: 800, height: 400)
        let items = TreemapLayoutEngine.layout(nodes: nodes, in: bounds, depth: 1)

        // 零字节节点应被过滤
        XCTAssertEqual(items.count, 3)
        XCTAssertFalse(items.contains(where: { $0.nodeID == "zero" }))
        XCTAssertTrue(items.allSatisfy { $0.depth == 1 })

        let totalCanvasArea = Double(bounds.width * bounds.height)
        let totalItemArea = items.reduce(0.0) { $0 + Double($1.rect.width * $1.rect.height) }
        XCTAssertEqual(totalItemArea, totalCanvasArea, accuracy: 1.0, "所有分区总面积必须守恒")

        let expectedRatios: [String: Double] = ["a": 0.6, "b": 0.3, "c": 0.1]
        for item in items {
            let ratio = Double(item.rect.width * item.rect.height) / totalCanvasArea
            let expected = expectedRatios[item.nodeID] ?? 0
            XCTAssertEqual(ratio, expected, accuracy: 0.01, "节点 \(item.nodeID) 面积比例应与 allocatedBytes 一致")

            // 严格落在画布边界内且无负宽高
            XCTAssertGreaterThanOrEqual(item.rect.width, 0)
            XCTAssertGreaterThanOrEqual(item.rect.height, 0)
            XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(item.rect))
        }

        // 两两互不重叠
        for i in 0..<items.count {
            for j in (i + 1)..<items.count {
                let intersection = items[i].rect.intersection(items[j].rect)
                let overlapArea = intersection.isNull ? 0.0 : Double(intersection.width * intersection.height)
                XCTAssertLessThan(overlapArea, 0.01, "矩形 \(items[i].nodeID) 与 \(items[j].nodeID) 不得重叠")
            }
        }
    }

    func testTreemapLayoutHandlesEmptyTinyAndInvalidBoundsSafely() {
        let sample = [
            makeFileNode(id: "n1", name: "n1", path: "/n1", allocatedBytes: 512),
            makeFileNode(id: "n2", name: "n2", path: "/n2", allocatedBytes: 256)
        ]

        // 空列表 / 零尺寸 / NaN 画布均安全返回空
        XCTAssertTrue(TreemapLayoutEngine.layout(nodes: [], in: CGRect(x: 0, y: 0, width: 200, height: 100)).isEmpty)
        XCTAssertTrue(TreemapLayoutEngine.layout(nodes: sample, in: .zero).isEmpty)
        XCTAssertTrue(TreemapLayoutEngine.layout(nodes: sample, in: CGRect(x: 0, y: 0, width: -10, height: 100)).isEmpty)
        XCTAssertTrue(TreemapLayoutEngine.layout(nodes: sample, in: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 100)).isEmpty)

        // 极小画布不崩溃、不产出 NaN 或负宽高
        let tinyBounds = CGRect(x: 0, y: 0, width: 0.5, height: 0.25)
        let tinyItems = TreemapLayoutEngine.layout(nodes: sample, in: tinyBounds)
        XCTAssertEqual(tinyItems.count, 2)
        for item in tinyItems {
            XCTAssertTrue(item.rect.origin.x.isFinite && item.rect.origin.y.isFinite)
            XCTAssertTrue(item.rect.width.isFinite && item.rect.height.isFinite)
            XCTAssertGreaterThanOrEqual(item.rect.width, 0)
            XCTAssertGreaterThanOrEqual(item.rect.height, 0)
        }
    }

    func testTreemapHitTestFindsMatchingTile() {
        let nodes = [
            makeFileNode(id: "left", name: "Left", path: "/left", allocatedBytes: 500),
            makeFileNode(id: "right", name: "Right", path: "/right", allocatedBytes: 500)
        ]
        let items = TreemapLayoutEngine.layout(nodes: nodes, in: CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertEqual(items.count, 2)

        let firstCenter = CGPoint(x: items[0].rect.midX, y: items[0].rect.midY)
        XCTAssertEqual(TreemapLayoutEngine.hitTest(point: firstCenter, in: items)?.nodeID, items[0].nodeID)
        XCTAssertNil(TreemapLayoutEngine.hitTest(point: CGPoint(x: 500, y: 500), in: items))
    }

    func testTreemapAccessibleSummaryUsesAllDrawnItemsAndBoundsSpokenEntries() {
        let amounts: [(String, Int64)] = [("Alpha", .max), ("Beta", .max), ("Gamma", .max), ("Delta", .max), ("Zero", 0)]
        let nodes = amounts.map { label, bytes in
            makeFileNode(id: label, name: label, path: "/"+label, allocatedBytes: bytes)
        }
        let items = TreemapLayoutEngine.layout(nodes: nodes, in: CGRect(x: 0, y: 0, width: 700, height: 400))
        let occluded = TreemapRectItem(nodeID: "occluded", label: "Occluded", allocatedBytes: .max,
                                      rect: CGRect(x: 0, y: 0, width: 2, height: 2), depth: 0, isDirectory: false)
        let input = Array(items.reversed()) + [occluded]
        let english = TreemapCanvasView.accessibleSummary(items: input, locale: Locale(identifier: "en"))
        let chinese = TreemapCanvasView.accessibleSummary(items: input, locale: Locale(identifier: "zh-Hans"))
        XCTAssertTrue(english.contains("Alpha: 25%; Beta: 25%; Delta: 25%"))
        XCTAssertTrue(english.contains("directory tree"))
        XCTAssertTrue(chinese.contains("主要物理占用比例"))
        XCTAssertFalse(english.contains("Gamma"))
        XCTAssertFalse(english.contains("Occluded"))
        XCTAssertFalse(chinese.contains("Zero"))
        XCTAssertTrue(TreemapCanvasView.accessibleSummary(items: [occluded], locale: Locale(identifier: "en"))
            .hasPrefix("No visible items"))
    }

    @MainActor
    func testTreemapAccessibleSummaryViewMountsWithoutActivatingWindow() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let nodes = [makeFileNode(id: "node", name: "Node", path: "/fixture/node", allocatedBytes: 100)]
        let host = NSHostingView(rootView: TreemapCanvasView(
            nodes: nodes, selectedNodeID: nil, depth: 0, onSelectNode: { _ in }, onDrillDown: { _ in }
        ).environment(\.locale, Locale(identifier: "en")))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.window === window)
        XCTAssertFalse(window.isKeyWindow || window.isVisible)
    }

    // MARK: - 2. 选择、下钻与面包屑回退测试

    @MainActor
    func testViewModelSelectionDrillDownAndBreadcrumbNavigation() {
        let tree = makeSyntheticTree()
        let viewModel = RadarViewModel(rootNode: tree)

        XCTAssertEqual(viewModel.currentRootNode?.id, "root")
        XCTAssertEqual(viewModel.breadcrumbStack.map(\.id), ["root"])
        XCTAssertFalse(viewModel.canNavigateUp)
        XCTAssertEqual(viewModel.selectedNodeID, "projects-dir")

        // 下钻至 Projects
        viewModel.drillDown(to: "projects-dir")
        XCTAssertEqual(viewModel.currentRootNode?.id, "projects-dir")
        XCTAssertEqual(viewModel.breadcrumbStack.map(\.id), ["root", "projects-dir"])
        XCTAssertEqual(viewModel.currentDepth, 1)
        XCTAssertTrue(viewModel.canNavigateUp)

        // 再下钻至 Build
        viewModel.drillDown(to: "build-dir")
        XCTAssertEqual(viewModel.currentRootNode?.id, "build-dir")
        XCTAssertEqual(viewModel.breadcrumbStack.map(\.id), ["root", "projects-dir", "build-dir"])
        XCTAssertEqual(viewModel.selectedNodeID, "deep-file")

        // 普通文件不应下钻
        viewModel.drillDown(to: "deep-file")
        XCTAssertEqual(viewModel.currentRootNode?.id, "build-dir")

        // 返回上一级
        viewModel.navigateUp()
        XCTAssertEqual(viewModel.currentRootNode?.id, "projects-dir")
        XCTAssertEqual(viewModel.breadcrumbStack.map(\.id), ["root", "projects-dir"])

        // 面包屑直接回退到根
        viewModel.navigateToBreadcrumb(nodeID: "root")
        XCTAssertEqual(viewModel.currentRootNode?.id, "root")
        XCTAssertFalse(viewModel.canNavigateUp)
    }

    // MARK: - 3. Quick Look 预览安全门禁测试

    @MainActor
    func testQuickLookPolicyAllowsOnlyAccessibleLocalConfirmedRegularFiles() {
        let safeFile = makeFileNode(
            id: "safe",
            name: "report.pdf",
            path: "/Users/test/report.pdf",
            allocatedBytes: 4096,
            entryType: .regularFile,
            permissionState: .accessible,
            datalessState: .local,
            isResolvedFileURLConfirmed: true
        )

        let decision = QuickLookPreviewPolicy.evaluate(safeFile)
        XCTAssertTrue(decision.isAllowed)
        XCTAssertEqual(decision, .allowed(url: URL(fileURLWithPath: "/Users/test/report.pdf", isDirectory: false)))
        XCTAssertNil(decision.denialMessage)
    }

    @MainActor
    func testQuickLookPolicyBlocksUnsafeOrDatalessOrUnconfirmedEntries() {
        let coordinator = QuickLookCoordinator()

        let blockedCases: [(String, RadarTreeNode, QuickLookDenialReason)] = [
            (
                "权限拒绝",
                makeFileNode(id: "p-denied", name: "secret.txt", path: "/Users/test/secret.txt", allocatedBytes: 100, permissionState: .denied),
                .permissionNotAccessible(.denied)
            ),
            (
                "权限未知",
                makeFileNode(id: "p-unknown", name: "unknown.txt", path: "/Users/test/unknown.txt", allocatedBytes: 100, permissionState: .unknown),
                .permissionNotAccessible(.unknown)
            ),
            (
                "云占位 dataless",
                makeFileNode(id: "d-dataless", name: "cloud.mov", path: "/Users/test/cloud.mov", allocatedBytes: 100, datalessState: .dataless),
                .notLocallyResident(.dataless)
            ),
            (
                "云占位 unknown",
                makeFileNode(id: "d-unknown", name: "cloud2.mov", path: "/Users/test/cloud2.mov", allocatedBytes: 100, datalessState: .unknown),
                .notLocallyResident(.unknown)
            ),
            (
                "路径解析未确认",
                makeFileNode(id: "unconfirmed", name: "unconfirmed.txt", path: "/Users/test/unconfirmed.txt", allocatedBytes: 100, isResolvedFileURLConfirmed: false),
                .resolvedURLNotConfirmed
            ),
            (
                "目录禁止预览",
                makeFileNode(id: "dir", name: "Folder", path: "/Users/test/Folder", allocatedBytes: 100, entryType: .directory),
                .notRegularFile(.directory)
            ),
            (
                "符号链接禁止预览",
                makeFileNode(id: "symlink", name: "link", path: "/Users/test/link", allocatedBytes: 100, entryType: .symbolicLink),
                .notRegularFile(.symbolicLink)
            )
        ]

        for (label, node, expectedReason) in blockedCases {
            let decision = coordinator.previewIfAllowed(node)
            XCTAssertFalse(decision.isAllowed, "\(label) 必须被安全门禁拦截")
            XCTAssertNil(coordinator.currentPreviewURL, "\(label) 被拦截后绝不能设置预览 URL")
            XCTAssertNotNil(decision.denialMessage)
            if case .denied(let reasons, _) = decision {
                XCTAssertTrue(reasons.contains(expectedReason), "\(label) 应包含拒绝原因 \(expectedReason)")
            } else {
                XCTFail("\(label) 应返回 .denied")
            }
        }
    }

    // MARK: - 4. 四时间与双口径格式化严格分离测试

    func testFourTimestampsAndDualSizeMetricsRemainStrictlySeparated() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let firstSeen = Date(timeIntervalSince1970: 1_700_009_000)
        let timestamps = TimestampSet(
            createdAt: created,
            modifiedAt: nil,
            accessedAt: nil,
            firstSeenAt: firstSeen
        )

        let rows = RadarFormatting.fourTimestampRows(for: timestamps)
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[0].label, "创建时间")
        XCTAssertNotEqual(rows[0].value, RadarFormatting.missingPlaceholder)
        XCTAssertEqual(rows[1].label, "修改时间")
        XCTAssertEqual(rows[1].value, RadarFormatting.missingPlaceholder, "缺失的修改时间严禁使用创建时间或首见时间替代")
        XCTAssertEqual(rows[2].label, "访问时间")
        XCTAssertEqual(rows[2].value, RadarFormatting.missingPlaceholder, "缺失的访问时间严禁使用其他时间替代")
        XCTAssertEqual(rows[3].label, "首见时间")
        XCTAssertNotEqual(rows[3].value, rows[0].value)

        // 双口径与未知可回收空间验证
        let metrics = SizeMetrics(logicalBytes: 1_000_000, allocatedBytes: 4096, estimatedReclaimableBytes: nil)
        let sizeRows = RadarFormatting.sizeSummaryRows(for: metrics)
        XCTAssertEqual(sizeRows.count, 3)
        XCTAssertEqual(sizeRows[0].label, "物理占用 (allocated)")
        XCTAssertEqual(sizeRows[1].label, "逻辑大小 (logical)")
        XCTAssertNotEqual(sizeRows[0].value, sizeRows[1].value)
        XCTAssertTrue(sizeRows[2].value.contains("未知"))
    }

    // MARK: - 5. #3 ScanResult 扁平条目重建完整目录树测试

    @MainActor
    func testBuildTreeFromScanResultReconstructsHierarchyAndCoverageSummary() {
        let now = Date(timeIntervalSince1970: 1_700_010_000)
        let rootEntry = ScannedEntry(
            node: FileNode(
                name: "Workspace",
                path: "/tmp/Workspace",
                identity: FileIdentity(volumeID: 1, fileID: 100),
                fileType: .directory,
                size: .zero,
                timestamps: TimestampSet(firstSeenAt: now),
                lastSeenAt: now,
                permissionState: .accessible
            ),
            linkCount: 2,
            isDuplicateHardLink: false,
            datalessState: .local,
            cloneStatus: .exclusive
        )
        let subDirEntry = ScannedEntry(
            node: FileNode(
                name: "Assets",
                path: "/tmp/Workspace/Assets",
                identity: FileIdentity(volumeID: 1, fileID: 101),
                fileType: .directory,
                size: .zero,
                timestamps: TimestampSet(firstSeenAt: now),
                lastSeenAt: now,
                permissionState: .accessible
            ),
            linkCount: 2,
            isDuplicateHardLink: false,
            datalessState: .local,
            cloneStatus: .exclusive
        )
        let fileA = ScannedEntry(
            node: FileNode(
                name: "bundle.bin",
                path: "/tmp/Workspace/Assets/bundle.bin",
                identity: FileIdentity(volumeID: 1, fileID: 102),
                fileType: .regularFile,
                size: SizeMetrics(logicalBytes: 12_000, allocatedBytes: 8_192, estimatedReclaimableBytes: 8_192),
                timestamps: TimestampSet(firstSeenAt: now),
                lastSeenAt: now,
                permissionState: .accessible
            ),
            linkCount: 1,
            isDuplicateHardLink: false,
            datalessState: .local,
            cloneStatus: .exclusive
        )
        let fileB = ScannedEntry(
            node: FileNode(
                name: "readme.md",
                path: "/tmp/Workspace/readme.md",
                identity: FileIdentity(volumeID: 1, fileID: 103),
                fileType: .regularFile,
                size: SizeMetrics(logicalBytes: 2_000, allocatedBytes: 4_096, estimatedReclaimableBytes: 4_096),
                timestamps: TimestampSet(firstSeenAt: now),
                lastSeenAt: now,
                permissionState: .accessible
            ),
            linkCount: 1,
            isDuplicateHardLink: false,
            datalessState: .local,
            cloneStatus: .exclusive
        )

        let scanResult = ScanResult(
            scanID: 1,
            rootPath: "/tmp/Workspace",
            rootVolumeID: 1,
            status: .completed,
            coverageScope: .partialWithGaps,
            coverageReasons: [.hasInaccessiblePaths],
            startedAt: now,
            finishedAt: now,
            entries: [rootEntry, subDirEntry, fileA, fileB],
            snapshots: [],
            gaps: [],
            totalLogicalBytes: 14_000,
            deduplicatedAllocatedBytes: 12_288,
            estimatedReclaimableBytes: 12_288,
            knownReclaimableBytes: 12_288,
            hasUnknownReclaimableItems: false,
            inaccessibleCount: 1,
            datalessFileCount: 0,
            datalessSkippedCount: 0,
            datalessUnknownCount: 0,
            volumeBoundaryCount: 0,
            symlinkSkippedCount: 0,
            zeroByteFileCount: 0,
            hardLinkDuplicateCount: 0
        )

        let viewModel = RadarViewModel()
        viewModel.loadScanResult(scanResult)

        XCTAssertNotNil(viewModel.rootNode)
        XCTAssertEqual(viewModel.rootNode?.size.allocatedBytes, 12_288)
        XCTAssertEqual(viewModel.rootNode?.size.logicalBytes, 14_000)
        XCTAssertEqual(viewModel.rootNode?.children.count, 2)
        XCTAssertEqual(viewModel.rootNode?.children.first?.name, "Assets")
        XCTAssertEqual(viewModel.rootNode?.children.first?.children.first?.name, "bundle.bin")
        XCTAssertEqual(viewModel.coverageSummary?.isComplete, false)
        XCTAssertTrue(viewModel.coverageSummary?.bannerText(isEnglish: false).contains("无权限缺口 1 项") == true)
    }

    // MARK: - 6. 大目录惰性行对象构建测试（5,000+ 节点）

    func testOutlineRowItemMaterializesChildrenLazilyForLargeTrees() {
        var directories: [RadarTreeNode] = []
        for dirIndex in 0..<10 {
            var files: [RadarTreeNode] = []
            for fileIndex in 0..<505 {
                files.append(
                    makeFileNode(
                        id: "f-\(dirIndex)-\(fileIndex)",
                        name: "file-\(fileIndex).dat",
                        path: "/large/dir-\(dirIndex)/file-\(fileIndex).dat",
                        allocatedBytes: 4096
                    )
                )
            }
            directories.append(
                makeFileNode(
                    id: "dir-\(dirIndex)",
                    name: "dir-\(dirIndex)",
                    path: "/large/dir-\(dirIndex)",
                    allocatedBytes: Int64(505 * 4096),
                    entryType: .directory,
                    children: files
                )
            )
        }
        let largeRoot = makeFileNode(
            id: "large-root",
            name: "large",
            path: "/large",
            allocatedBytes: Int64(5050 * 4096),
            entryType: .directory,
            children: directories
        )

        let rootWrapper = RadarOutlineRowItem(node: largeRoot)
        XCTAssertFalse(rootWrapper.hasMaterializedChildren)
        XCTAssertEqual(rootWrapper.childCount, 10)
        XCTAssertEqual(rootWrapper.countMaterializedItems(), 1, "初始化根包装对象时绝不能递归创建整树行对象")

        // 仅展开第一层目录时，只创建第一层 10 个直接子节点，不实例化 5,050 个孙子文件
        _ = rootWrapper.child(at: 0)
        XCTAssertTrue(rootWrapper.hasMaterializedChildren)
        XCTAssertEqual(rootWrapper.countMaterializedItems(), 11)
        XCTAssertFalse(rootWrapper.child(at: 0).hasMaterializedChildren)
    }

    // MARK: - 7. Quick Look 交付回调实时复核漂移撤销测试

    @MainActor
    func testQuickLookCoordinatorRevokesPreviewWhenLiveStateDriftsBeforeDelivery() {
        final class DriftingSampler: FileSystemSampling, @unchecked Sendable {
            private let lock = NSLock()
            private var currentMetadata: PosixSampledMetadata

            init(initial: PosixSampledMetadata) {
                self.currentMetadata = initial
            }

            func update(_ next: PosixSampledMetadata) {
                lock.lock()
                defer { lock.unlock() }
                currentMetadata = next
            }

            func canonicalizeRootPath(_ path: String) -> String { path }

            func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError> {
                lock.lock()
                defer { lock.unlock() }
                return .success(currentMetadata)
            }

            func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError> {
                .success([])
            }

            func volumeUUID(for path: String) -> UUID? { nil }
        }

        let now = Date()
        let path = "/Users/test/live-check.txt"
        let originalIdentity = FileIdentity(volumeID: 1, fileID: 9001)
        let node = makeFileNode(
            id: "live-node",
            name: "live-check.txt",
            path: path,
            allocatedBytes: 4096,
            entryType: .regularFile,
            permissionState: .accessible,
            datalessState: .local,
            isResolvedFileURLConfirmed: true
        )
        let exactNode = RadarTreeNode(
            id: node.id,
            identity: originalIdentity,
            name: node.name,
            path: path,
            entryType: .regularFile,
            size: node.size,
            timestamps: node.timestamps,
            permissionState: .accessible,
            datalessState: .local,
            cloneStatus: .exclusive,
            isResolvedFileURLConfirmed: true
        )

        let sampler = DriftingSampler(
            initial: PosixSampledMetadata(
                path: path,
                name: "live-check.txt",
                identity: originalIdentity,
                fileType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                linkCount: 1,
                timestamps: TimestampSet(firstSeenAt: now),
                flags: 0,
                datalessState: .local,
                cloneStatus: .exclusive,
                permissionState: .accessible
            )
        )

        let verifier = ScannerQuickLookLiveVerifier(sampler: sampler) { .confirmed(sampler.canonicalizeRootPath($0)) }
        let coordinator = QuickLookCoordinator(liveVerifier: verifier)

        // 默认系统面板保守禁用，不登记真实 URL
        XCTAssertFalse(coordinator.isSystemPanelEnabled)

        // 注入假面板验证完整生命周期：允许 -> 漂移撤销 -> 换选中/退出清理（绝不打开真实系统面板）
        @MainActor
        final class MockPanelController: QuickLookPanelControlling {
            var presentCount = 0
            var reloadCount = 0
            var closeCount = 0
            func present(dataSource: any QLPreviewPanelDataSource, delegate: any QLPreviewPanelDelegate) { presentCount += 1 }
            func reload() { reloadCount += 1 }
            func close() { closeCount += 1 }
        }

        let mockPanel = MockPanelController()
        let panelCoordinator = QuickLookCoordinator(
            liveVerifier: verifier,
            isSystemPanelEnabled: true,
            panelController: mockPanel
        )

        // 初审通过并登记假面板
        let initialDecision = panelCoordinator.previewIfAllowed(exactNode)
        XCTAssertTrue(initialDecision.isAllowed)
        XCTAssertNotNil(panelCoordinator.currentPreviewURL)
        XCTAssertEqual(mockPanel.presentCount, 1)
        XCTAssertEqual(panelCoordinator.numberOfPreviewItems(in: nil), 1)

        // 切换选中项时自动清理并关闭假面板
        let viewModel = RadarViewModel(rootNode: makeSyntheticTree(), quickLookCoordinator: panelCoordinator)
        viewModel.selectNode(id: "cache-file")
        XCTAssertNil(panelCoordinator.currentPreviewURL)
        XCTAssertEqual(mockPanel.closeCount, 1)

        // 重新登记后，在系统回调前发生状态漂移（变为云占位且 inode 变化）
        XCTAssertTrue(panelCoordinator.previewIfAllowed(exactNode).isAllowed)
        XCTAssertEqual(mockPanel.presentCount, 2)
        sampler.update(
            PosixSampledMetadata(
                path: path,
                name: "live-check.txt",
                identity: FileIdentity(volumeID: 1, fileID: 9999),
                fileType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 0,
                linkCount: 1,
                timestamps: TimestampSet(firstSeenAt: now),
                flags: 0,
                datalessState: .dataless,
                cloneStatus: .exclusive,
                permissionState: .accessible
            )
        )

        // 数据源回调不重入关面板，直接返回 0 / nil 并清除内部 URL
        XCTAssertNil(panelCoordinator.previewPanel(nil, previewItemAt: 0))
        XCTAssertNil(panelCoordinator.currentPreviewURL)
        XCTAssertEqual(panelCoordinator.numberOfPreviewItems(in: nil), 0)
        XCTAssertEqual(panelCoordinator.lastDecision?.isAllowed, false)

        // 主动复核在漂移时触发关闭面板
        sampler.update(
            PosixSampledMetadata(
                path: path,
                name: "live-check.txt",
                identity: originalIdentity,
                fileType: .regularFile,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                linkCount: 1,
                timestamps: TimestampSet(firstSeenAt: now),
                flags: 0,
                datalessState: .local,
                cloneStatus: .exclusive,
                permissionState: .accessible
            )
        )
        XCTAssertTrue(panelCoordinator.previewIfAllowed(exactNode).isAllowed)
        sampler.update(
            PosixSampledMetadata(
                path: path,
                name: "live-check.txt",
                identity: FileIdentity(volumeID: 1, fileID: 8888),
                fileType: .symbolicLink,
                logicalBytes: 4096,
                allocatedBytes: 0,
                linkCount: 1,
                timestamps: TimestampSet(firstSeenAt: now),
                flags: 0,
                datalessState: .local,
                cloneStatus: .exclusive,
                permissionState: .accessible
            )
        )
        XCTAssertEqual(panelCoordinator.revalidateActivePreview()?.isAllowed, false)
        XCTAssertEqual(mockPanel.closeCount, 2)
    }

    // MARK: - 8. 硬链接去重口径统一与原始路径和区分测试

    func testBuildTreeDeduplicatesHardLinksAcrossSubdirectoriesConsistentWithScanResult() {
        let now = Date(timeIntervalSince1970: 1_700_020_000)
        let sharedID = FileIdentity(volumeID: 1, fileID: 777)

        let dir1 = ScannedEntry(
            node: FileNode(name: "A", path: "/tmp/HL/A", identity: FileIdentity(volumeID: 1, fileID: 10), fileType: .directory, size: .zero, timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
            linkCount: 2, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .exclusive
        )
        let dir2 = ScannedEntry(
            node: FileNode(name: "B", path: "/tmp/HL/B", identity: FileIdentity(volumeID: 1, fileID: 11), fileType: .directory, size: .zero, timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
            linkCount: 2, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .exclusive
        )
        let link1 = ScannedEntry(
            node: FileNode(name: "h1.bin", path: "/tmp/HL/A/h1.bin", identity: sharedID, fileType: .regularFile, size: SizeMetrics(logicalBytes: 10_000, allocatedBytes: 8_192), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
            linkCount: 2, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .unknown
        )
        let link2 = ScannedEntry(
            node: FileNode(name: "h2.bin", path: "/tmp/HL/B/h2.bin", identity: sharedID, fileType: .regularFile, size: SizeMetrics(logicalBytes: 10_000, allocatedBytes: 8_192), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
            linkCount: 2, isDuplicateHardLink: true, datalessState: .local, cloneStatus: .unknown
        )

        let scanResult = ScanResult(
            scanID: 2, rootPath: "/tmp/HL", rootVolumeID: 1, status: .completed,
            coverageScope: .complete, coverageReasons: [],
            startedAt: now, finishedAt: now,
            entries: [dir1, dir2, link1, link2],
            snapshots: [], gaps: [],
            totalLogicalBytes: 20_000, deduplicatedAllocatedBytes: 8_192,
            estimatedReclaimableBytes: nil, knownReclaimableBytes: 0, hasUnknownReclaimableItems: true,
            inaccessibleCount: 0, datalessFileCount: 0, datalessSkippedCount: 0, datalessUnknownCount: 0,
            volumeBoundaryCount: 0, symlinkSkippedCount: 0, zeroByteFileCount: 0, hardLinkDuplicateCount: 1
        )

        let root = RadarTreeNode.buildTree(from: scanResult)
        XCTAssertEqual(root?.size.allocatedBytes, 8_192, "根节点去重物理占用必须与 ScanResult.deduplicatedAllocatedBytes 一致")
        XCTAssertEqual(root?.rawPathAllocatedBytes, 16_384, "原始路径物理块之和应独立保留以作区分")
    }

    func testBuildTreeMatchesScanResultDeduplicatedBytesForMixedEntries() {
        let now = Date(timeIntervalSince1970: 1_700_025_000)
        let sharedID = FileIdentity(volumeID: 1, fileID: 500)
        let zeroID = FileIdentity(volumeID: 0, fileID: 0)

        let entries: [ScannedEntry] = [
            // 目录自身带 4096 元数据块：不计入 deduplicatedAllocatedBytes，仅计入 rawPathAllocatedBytes
            ScannedEntry(
                node: FileNode(name: "Mix", path: "/tmp/Mix", identity: FileIdentity(volumeID: 1, fileID: 10), fileType: .directory, size: SizeMetrics(logicalBytes: 512, allocatedBytes: 4096), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
                linkCount: 2, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .exclusive
            ),
            // 可访问普通文件 + 硬链接副本（只计 1 次 8192）
            ScannedEntry(
                node: FileNode(name: "a1.bin", path: "/tmp/Mix/a1.bin", identity: sharedID, fileType: .regularFile, size: SizeMetrics(logicalBytes: 10_000, allocatedBytes: 8_192), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
                linkCount: 2, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .unknown
            ),
            ScannedEntry(
                node: FileNode(name: "a2.bin", path: "/tmp/Mix/a2.bin", identity: sharedID, fileType: .regularFile, size: SizeMetrics(logicalBytes: 10_000, allocatedBytes: 8_192), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
                linkCount: 2, isDuplicateHardLink: true, datalessState: .local, cloneStatus: .unknown
            ),
            // 2 个身份为零但可访问的普通文件：不去重，各自累计 4096 + 2048 = 6144
            ScannedEntry(
                node: FileNode(name: "z1.bin", path: "/tmp/Mix/z1.bin", identity: zeroID, fileType: .regularFile, size: SizeMetrics(logicalBytes: 3_000, allocatedBytes: 4_096), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
                linkCount: 1, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .exclusive
            ),
            ScannedEntry(
                node: FileNode(name: "z2.bin", path: "/tmp/Mix/z2.bin", identity: zeroID, fileType: .regularFile, size: SizeMetrics(logicalBytes: 1_500, allocatedBytes: 2_048), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
                linkCount: 1, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .exclusive
            ),
            // 符号链接与不可达 .denied 条目：均不计入 deduplicatedAllocatedBytes，仅留在 rawPathAllocatedBytes
            ScannedEntry(
                node: FileNode(name: "sym", path: "/tmp/Mix/sym", identity: FileIdentity(volumeID: 1, fileID: 601), fileType: .symbolicLink, size: SizeMetrics(logicalBytes: 32, allocatedBytes: 4_096), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .accessible),
                linkCount: 1, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .exclusive
            ),
            ScannedEntry(
                node: FileNode(name: "secret.dat", path: "/tmp/Mix/secret.dat", identity: FileIdentity(volumeID: 1, fileID: 602), fileType: .regularFile, size: SizeMetrics(logicalBytes: 9_999, allocatedBytes: 16_384), timestamps: TimestampSet(firstSeenAt: now), lastSeenAt: now, permissionState: .denied),
                linkCount: 1, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .unknown
            )
        ]

        // #3 口径：8192 + 4096 + 2048 = 14_336；逻辑大小：10_000 + 10_000 + 3_000 + 1_500 = 24_500
        let expectedDeduplicated: Int64 = 14_336
        let expectedLogical: Int64 = 24_500
        let expectedRaw: Int64 = 4096 + 8192 + 8192 + 4096 + 2048 + 4096 + 16384

        let scanResult = ScanResult(
            scanID: 3, rootPath: "/tmp/Mix", rootVolumeID: 1, status: .completed,
            coverageScope: .partialWithGaps, coverageReasons: [.hasInaccessiblePaths],
            startedAt: now, finishedAt: now,
            entries: entries, snapshots: [], gaps: [],
            totalLogicalBytes: expectedLogical,
            deduplicatedAllocatedBytes: expectedDeduplicated,
            estimatedReclaimableBytes: nil, knownReclaimableBytes: 6_144, hasUnknownReclaimableItems: true,
            inaccessibleCount: 1, datalessFileCount: 0, datalessSkippedCount: 0, datalessUnknownCount: 0,
            volumeBoundaryCount: 0, symlinkSkippedCount: 1, zeroByteFileCount: 0, hardLinkDuplicateCount: 1
        )

        let root = RadarTreeNode.buildTree(from: scanResult)
        XCTAssertEqual(root?.size.allocatedBytes, scanResult.deduplicatedAllocatedBytes, "根节点物理占用必须与 ScanResult.deduplicatedAllocatedBytes 完全一致")
        XCTAssertEqual(root?.size.logicalBytes, scanResult.totalLogicalBytes, "根节点逻辑大小必须与 ScanResult.totalLogicalBytes 完全一致")
        XCTAssertEqual(root?.rawPathAllocatedBytes, expectedRaw, "原始路径块之和应包含所有条目并独立保留")
    }

    // MARK: - 9. 扫描代次隔离与大目录截断提示测试

    @MainActor
    func testRadarViewModelScanGenerationAdvancesOnCancelAndLoad() {
        let viewModel = RadarViewModel()
        let gen0 = viewModel.currentScanGeneration
        viewModel.cancelScan()
        XCTAssertGreaterThan(viewModel.currentScanGeneration, gen0)

        let gen1 = viewModel.currentScanGeneration
        viewModel.loadTree(makeSyntheticTree())
        XCTAssertGreaterThan(viewModel.currentScanGeneration, gen1)
    }

    func testOutlineRowItemTruncationNoticeAndPagination() {
        let children = (0..<5).map { idx in
            makeFileNode(id: "c-\(idx)", name: "item-\(idx)", path: "/paged/item-\(idx)", allocatedBytes: 4096)
        }
        let pagedRoot = makeFileNode(
            id: "paged-root",
            name: "paged",
            path: "/paged",
            allocatedBytes: Int64(5 * 4096),
            entryType: .directory,
            children: children
        )

        let wrapper = RadarOutlineRowItem(node: pagedRoot, pageSize: 3)
        XCTAssertEqual(wrapper.childCount, 4, "3 条可见子节点 + 1 条截断提示行")
        let notice = wrapper.child(at: 3)
        XCTAssertTrue(notice.isTruncationNotice)
        XCTAssertEqual(notice.remainingHiddenCount, 2)

        wrapper.loadNextPage()
        XCTAssertEqual(wrapper.childCount, 5, "加载下一批后全部 5 项可见且无截断提示")
        XCTAssertFalse(wrapper.child(at: 4).isTruncationNotice)
    }

    // MARK: - #45 选定目录展示模型与布局回归

    private static func makeTestTreeRoot() -> RadarTreeNode {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("radar-test-root", isDirectory: true).path
        let studio = base + "/Studio"
        let renders = studio + "/Renders"
        let assets = base + "/Assets"
        let empty = base + "/Empty"
        let makeNode: (UInt64, String, String, FileEntryType, Int64, [RadarTreeNode]) -> RadarTreeNode = { id, name, path, type, bytes, children in
            RadarTreeNode(
                identity: FileIdentity(volumeID: 0, fileID: id),
                name: name,
                path: path,
                entryType: type,
                size: SizeMetrics(logicalBytes: bytes, allocatedBytes: bytes),
                timestamps: TimestampSet(firstSeenAt: Date(timeIntervalSince1970: 1_700_000_000)),
                permissionState: .unknown,
                datalessState: .unknown,
                cloneStatus: .unknown,
                isResolvedFileURLConfirmed: false,
                children: children
            )
        }
        let makeFile: (UInt64, String, String, Int64) -> RadarTreeNode = { id, name, dir, mb in
            makeNode(id, name, dir + "/" + name, .regularFile, mb * 1_000_000, [])
        }
        let makeDir: (UInt64, String, String, [RadarTreeNode]) -> RadarTreeNode = { id, name, path, children in
            let sum = children.reduce(Int64(0)) { $0 + $1.size.allocatedBytes }
            return makeNode(id, name, path, .directory, sum, children)
        }
        return makeDir(1, "TestRoot", base, [
            makeDir(2, "Studio", studio, [
                makeDir(3, "Renders", renders, [
                    makeFile(4, "teaser.mov", renders, 380),
                    makeFile(5, "preview.mp4", renders, 170)
                ]),
                makeFile(6, "soundtrack.aac", studio, 140)
            ]),
            makeDir(7, "Assets", assets, [
                makeFile(8, "textures.pack", assets, 290),
                makeFile(9, "fonts.pack", assets, 110)
            ]),
            makeFile(10, "notes.pdf", base, 125),
            makeDir(11, "Empty", empty, [])
        ])
    }

    @MainActor
    func testSelectedDirectoryPresentationNeverProvidesFileActionsWithoutScan() {
        let root = Self.makeTestTreeRoot()
        XCTAssertFalse(RadarMapPresentation.selectedDirectory.allowsFileActions)
        XCTAssertTrue(RadarMapPresentation.scan.allowsFileActions)

        let model = RadarViewModel(rootNode: root)
        XCTAssertNil(model.coverageSummary)
        XCTAssertNil(model.scanProgress)
        XCTAssertNil(model.quickLookCoordinator)
        XCTAssertFalse(model.isScanning)
    }

    @MainActor
    func testSelectedDirectorySelectionDrillAndReturnRemainConsistentAcrossResize() throws {
        let root = Self.makeTestTreeRoot()
        let model = RadarViewModel(rootNode: root)
        let narrow = CGRect(x: 0, y: 0, width: 620, height: 205)
        let wide = CGRect(x: 0, y: 0, width: 930, height: 275)
        XCTAssertFalse(RadarMapPresentation.selectedDirectory.showsSideInspector(at: narrow.width))
        XCTAssertTrue(RadarMapPresentation.selectedDirectory.showsSideInspector(at: wide.width))
        XCTAssertFalse(RadarMapPresentation.selectedDirectory.showsSideInspector(at: .infinity))

        let assets = try XCTUnwrap(root.children.first { $0.name == "Assets" })
        let assetsTile = try XCTUnwrap(model.treemapItems(in: narrow).first { $0.nodeID == assets.id })
        let point = CGPoint(x: assetsTile.rect.midX, y: assetsTile.rect.midY)
        model.selectNode(id: TreemapLayoutEngine.hitTest(point: point, in: model.treemapItems(in: narrow))?.nodeID)
        XCTAssertEqual(model.selectedNode, assets)
        XCTAssertTrue(model.treemapItems(in: wide).contains { $0.nodeID == model.selectedNodeID })

        model.drillDown(to: assets.id)
        XCTAssertEqual(model.breadcrumbStack.map(\.id), [root.id, assets.id])
        XCTAssertEqual(model.treemapItems(in: wide).count, 2)
        XCTAssertEqual(model.selectedNodeID, assets.children.first?.id)
        model.navigateToBreadcrumb(nodeID: root.id)
        XCTAssertEqual(model.currentRootNode, root)
        XCTAssertFalse(model.canNavigateUp)

        let empty = try XCTUnwrap(root.children.first { $0.name == "Empty" })
        model.drillDown(to: empty.id)
        XCTAssertEqual(model.currentRootNode, empty)
        XCTAssertTrue(model.treemapItems(in: narrow).isEmpty)
        model.navigateUp()
        XCTAssertEqual(model.currentRootNode, root)
    }

    @MainActor
    func testOutlineProjectsSelectionOnFirstMountAndRootReplacement() throws {
        let root = Self.makeTestTreeRoot()
        let studio = try XCTUnwrap(root.children.first)
        let representable = RadarOutlineViewRepresentable(
            rootNode: root, selectedNodeID: studio.id,
            onSelectNode: { _ in XCTFail("应用模型选中时不应反写暂时未就绪的 UI") },
            onDrillDown: { _ in XCTFail("投影不会导航") },
            onRequestQuickLook: { XCTFail("只读模式不应调用 Quick Look") }
        )
        let outline = RadarSpaceOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("radar.col.name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        let coordinator = representable.makeCoordinator()
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.outlineView = outline

        coordinator.updateRoot(root, selectedNodeID: studio.id, isEnglish: false)
        XCTAssertEqual(outline.selectedRow, 0)
        let renders = try XCTUnwrap(studio.children.first)
        coordinator.updateRoot(studio, selectedNodeID: renders.id, isEnglish: false)
        XCTAssertEqual(outline.selectedRow, 0)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? RadarOutlineRowItem)?.node.id, renders.id)
    }

    // MARK: - #61 MBP 实窗验证大目录分页与选择（纯内存合成树）

    private struct LargeTreeFixture {
        let root: RadarTreeNode
        let totalNodeCount: Int
        let bulkChildCount: Int
        let nestedChildCount: Int
        let deepGrandchildCount: Int
        let unopenedChildCount: Int
    }

    private func makeLargeSyntheticTree() -> LargeTreeFixture {
        let deepGrandchildCount = 200
        let nestedDirectCount = 50 // 1 deep-bucket + 49 files
        let bulkFileCount = 10_119 // 1 nested-dir + 10_119 files = 10_120 (> defaultPageSize 10_000)
        let unopenedChildCount = 150

        let deepChildren: [RadarTreeNode] = (0..<deepGrandchildCount).map { idx in
            let name = String(format: "deep-%03d.log", idx)
            return makeFileNode(
                id: String(format: "deep-file-%03d", idx),
                name: name,
                path: "spaceguard-example:/large-tree/BulkArchive/NestedLogs/DeepBucket/\(name)",
                allocatedBytes: 4_096,
                permissionState: .unknown,
                datalessState: .unknown,
                cloneStatus: .unknown,
                isResolvedFileURLConfirmed: false
            )
        }
        let deepBucket = makeFileNode(
            id: "deep-bucket",
            name: "DeepBucket",
            path: "spaceguard-example:/large-tree/BulkArchive/NestedLogs/DeepBucket",
            allocatedBytes: deepChildren.reduce(0) { $0 + $1.size.allocatedBytes },
            entryType: .directory,
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false,
            children: deepChildren
        )

        var nestedChildren: [RadarTreeNode] = [deepBucket]
        nestedChildren.reserveCapacity(nestedDirectCount)
        for idx in 1..<nestedDirectCount {
            let name = String(format: "nested-%03d.txt", idx)
            nestedChildren.append(
                makeFileNode(
                    id: String(format: "nested-file-%03d", idx),
                    name: name,
                    path: "spaceguard-example:/large-tree/BulkArchive/NestedLogs/\(name)",
                    allocatedBytes: 2_048,
                    permissionState: .unknown,
                    datalessState: .unknown,
                    cloneStatus: .unknown,
                    isResolvedFileURLConfirmed: false
                )
            )
        }
        let nestedDir = makeFileNode(
            id: "nested-dir",
            name: "NestedLogs",
            path: "spaceguard-example:/large-tree/BulkArchive/NestedLogs",
            allocatedBytes: nestedChildren.reduce(0) { $0 + $1.size.allocatedBytes },
            entryType: .directory,
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false,
            children: nestedChildren
        )

        var bulkChildren: [RadarTreeNode] = [nestedDir]
        bulkChildren.reserveCapacity(1 + bulkFileCount)
        for idx in 1...bulkFileCount {
            let id = String(format: "bulk-file-%05d", idx)
            let name = "\(id).bin"
            bulkChildren.append(
                makeFileNode(
                    id: id,
                    name: name,
                    path: "spaceguard-example:/large-tree/BulkArchive/\(name)",
                    allocatedBytes: Int64(20_000 - idx),
                    permissionState: .unknown,
                    datalessState: .unknown,
                    cloneStatus: .unknown,
                    isResolvedFileURLConfirmed: false
                )
            )
        }
        let bulkDir = makeFileNode(
            id: "bulk-dir",
            name: "BulkArchive",
            path: "spaceguard-example:/large-tree/BulkArchive",
            allocatedBytes: bulkChildren.reduce(0) { $0 + $1.size.allocatedBytes },
            entryType: .directory,
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false,
            children: bulkChildren
        )

        let unopenedChildren: [RadarTreeNode] = (0..<unopenedChildCount).map { idx in
            let name = String(format: "unopened-%03d.dat", idx)
            return makeFileNode(
                id: String(format: "unopened-file-%03d", idx),
                name: name,
                path: "spaceguard-example:/large-tree/UnopenedArchive/\(name)",
                allocatedBytes: 8_192,
                permissionState: .unknown,
                datalessState: .unknown,
                cloneStatus: .unknown,
                isResolvedFileURLConfirmed: false
            )
        }
        let unopenedDir = makeFileNode(
            id: "unopened-dir",
            name: "UnopenedArchive",
            path: "spaceguard-example:/large-tree/UnopenedArchive",
            allocatedBytes: unopenedChildren.reduce(0) { $0 + $1.size.allocatedBytes },
            entryType: .directory,
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false,
            children: unopenedChildren
        )

        let summaryFile = makeFileNode(
            id: "summary-file",
            name: "summary.dat",
            path: "spaceguard-example:/large-tree/summary.dat",
            allocatedBytes: 1_048_576,
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false
        )

        let rootChildren = [bulkDir, unopenedDir, summaryFile]
        let root = makeFileNode(
            id: "large-root",
            name: "SyntheticLargeRoot",
            path: "spaceguard-example:/large-tree",
            allocatedBytes: rootChildren.reduce(0) { $0 + $1.size.allocatedBytes },
            entryType: .directory,
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false,
            children: rootChildren
        )

        // 1(root) + 1(bulk) + 1(nested) + 1(deepBucket) + 200 + 49 + 10119 + 1(unopened) + 150 + 1(summary) = 10_524
        let totalCount = 1 + 1 + 1 + nestedDirectCount + deepGrandchildCount + bulkFileCount + 1 + unopenedChildCount + 1
        return LargeTreeFixture(
            root: root,
            totalNodeCount: totalCount,
            bulkChildCount: 1 + bulkFileCount,
            nestedChildCount: nestedDirectCount,
            deepGrandchildCount: deepGrandchildCount,
            unopenedChildCount: unopenedChildCount
        )
    }

    @MainActor
    private func findOutlineView(in view: NSView) -> RadarSpaceOutlineView? {
        if let outline = view as? RadarSpaceOutlineView {
            return outline
        }
        for subview in view.subviews {
            if let found = findOutlineView(in: subview) {
                return found
            }
        }
        return nil
    }

    @MainActor
    private func pumpMainRunLoop(window: NSWindow, duration: TimeInterval = 0.02) {
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
        window.layoutIfNeeded()
    }

    @MainActor
    private func mountRealRadarWindow(
        viewModel: RadarViewModel,
        mode: RadarMapPresentation = .selectedDirectory,
        width: CGFloat = 1120
    ) throws -> (window: NSWindow, outlineView: RadarSpaceOutlineView) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(
            rootView: SpaceRadarMapView(viewModel: viewModel, localization: nil, mode: mode)
        )
        window.contentView = hostingView
        window.layoutIfNeeded()

        var foundOutline: RadarSpaceOutlineView?
        for _ in 0..<50 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            window.layoutIfNeeded()
            if let outline = findOutlineView(in: hostingView) {
                foundOutline = outline
                break
            }
        }
        let outlineView = try XCTUnwrap(foundOutline, "真实 AppKit 窗口应挂载 RadarSpaceOutlineView")
        return (window, outlineView)
    }

    @MainActor
    private func countMaterializedRowItems(in outlineView: NSOutlineView) -> Int {
        var total = 1 // currentRootItem 本身
        for row in 0..<outlineView.numberOfRows where outlineView.level(forRow: row) == 0 {
            if let topItem = outlineView.item(atRow: row) as? RadarOutlineRowItem {
                total += topItem.countMaterializedItems()
            }
        }
        return total
    }

    @MainActor
    private func findLoadedRow(in outlineView: NSOutlineView, matching predicate: (RadarOutlineRowItem) -> Bool) -> (row: Int, item: RadarOutlineRowItem)? {
        for row in 0..<outlineView.numberOfRows {
            if let item = outlineView.item(atRow: row) as? RadarOutlineRowItem, predicate(item) {
                return (row, item)
            }
        }
        return nil
    }

    @MainActor
    func testLargeTreeRealWindowExpandCollapseAndLazyMaterialization() throws {
        let fixture = makeLargeSyntheticTree()
        XCTAssertEqual(fixture.totalNodeCount, 10_524)

        let viewModel = RadarViewModel(rootNode: fixture.root)
        let mounted = try mountRealRadarWindow(viewModel: viewModel)
        let window = mounted.window
        let outline = mounted.outlineView
        defer {
            window.orderOut(nil)
            window.close()
        }

        XCTAssertNil(viewModel.quickLookCoordinator)
        XCTAssertFalse(viewModel.isScanning)
        XCTAssertNil(viewModel.coverageSummary)
        XCTAssertEqual(outline.numberOfRows, 3, "初始未展开仅应展示 3 个顶层节点")

        let initialMaterialized = countMaterializedRowItems(in: outline)
        XCTAssertEqual(initialMaterialized, 4, "初始仅物化根与 3 个顶层行")

        let bulkEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-dir" })
        let unopenedEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "unopened-dir" })
        XCTAssertFalse(bulkEntry.item.hasMaterializedChildren)
        XCTAssertFalse(unopenedEntry.item.hasMaterializedChildren)

        let clock = ContinuousClock()
        var expandDurationsMs: [Double] = []
        for cycle in 1...3 {
            let start = clock.now
            outline.expandItem(bulkEntry.item)
            pumpMainRunLoop(window: window)
            let elapsed = clock.now - start
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            expandDurationsMs.append(ms)

            XCTAssertEqual(outline.numberOfRows, 3 + RadarOutlineRowItem.defaultPageSize + 1, "第 \(cycle) 轮展开仅应物化单页 10,000 + 1 条截断提示")
            let noticeRow = 1 + RadarOutlineRowItem.defaultPageSize
            let noticeItem = try XCTUnwrap(outline.item(atRow: noticeRow) as? RadarOutlineRowItem)
            XCTAssertTrue(noticeItem.isTruncationNotice)
            XCTAssertEqual(noticeItem.remainingHiddenCount, fixture.bulkChildCount - RadarOutlineRowItem.defaultPageSize)

            let nestedEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "nested-dir" })
            XCTAssertFalse(nestedEntry.item.hasMaterializedChildren, "未展开子目录绝不提前物化后代")
            XCTAssertFalse(unopenedEntry.item.hasMaterializedChildren, "未展开同级目录绝不提前物化")
            XCTAssertEqual(countMaterializedRowItems(in: outline), 1 + 3 + RadarOutlineRowItem.defaultPageSize + 1)

            outline.collapseItem(bulkEntry.item)
            pumpMainRunLoop(window: window)
            XCTAssertEqual(outline.numberOfRows, 3, "第 \(cycle) 轮收起后应恢复为 3 行")
        }

        print("[RadarLargeTreeVerify] test=expand_collapse nodes=\(fixture.totalNodeCount) cycles=3 expand_ms=\(expandDurationsMs.map { String(format: "%.2f", $0) }.joined(separator: ","))")
    }

    @MainActor
    func testLargeTreeRealWindowPaginationPreservesExpandedSubtreeAndSelectionSync() throws {
        let fixture = makeLargeSyntheticTree()
        let viewModel = RadarViewModel(rootNode: fixture.root)
        let mounted = try mountRealRadarWindow(viewModel: viewModel)
        let window = mounted.window
        let outline = mounted.outlineView
        defer {
            window.orderOut(nil)
            window.close()
        }

        let bulkEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-dir" })
        let unopenedEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "unopened-dir" })
        outline.expandItem(bulkEntry.item)
        pumpMainRunLoop(window: window)

        let nestedEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "nested-dir" })
        outline.expandItem(nestedEntry.item)
        pumpMainRunLoop(window: window)

        XCTAssertTrue(outline.isItemExpanded(nestedEntry.item))
        XCTAssertEqual(outline.numberOfRows, 3 + RadarOutlineRowItem.defaultPageSize + 1 + fixture.nestedChildCount)
        let deepBucketEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "deep-bucket" })
        XCTAssertFalse(deepBucketEntry.item.hasMaterializedChildren, "深层未展开孙节点绝不提前物化")

        // 先模拟用户选中第 1 页中的文件 bulk-file-00001
        let page1Entry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-file-00001" })
        outline.selectRowIndexes(IndexSet(integer: page1Entry.row), byExtendingSelection: false)
        pumpMainRunLoop(window: window)
        XCTAssertEqual(viewModel.selectedNodeID, "bulk-file-00001")
        XCTAssertEqual(viewModel.selectedNode?.name, "bulk-file-00001.bin")

        // 点击截断提示行触发加载下一页
        let noticeEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.isTruncationNotice })
        let clock = ContinuousClock()
        let paginateStart = clock.now
        outline.selectRowIndexes(IndexSet(integer: noticeEntry.row), byExtendingSelection: false)
        pumpMainRunLoop(window: window)
        let paginateElapsed = clock.now - paginateStart
        let paginateMs = Double(paginateElapsed.components.seconds) * 1000.0 + Double(paginateElapsed.components.attoseconds) / 1e15

        XCTAssertNil(findLoadedRow(in: outline) { $0.isTruncationNotice }, "加载完剩余 120 项后截断提示行应消失")
        XCTAssertTrue(outline.isItemExpanded(nestedEntry.item), "加载下一页后已展开的子目录必须保持展开状态")
        XCTAssertEqual(outline.numberOfRows, 3 + fixture.bulkChildCount + fixture.nestedChildCount)
        XCTAssertFalse(deepBucketEntry.item.hasMaterializedChildren)
        XCTAssertFalse(unopenedEntry.item.hasMaterializedChildren)

        // 点击截断行加载下一页不应丢失原模型选中或同步状态
        XCTAssertEqual(viewModel.selectedNodeID, "bulk-file-00001")
        let syncedPage1Row = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-file-00001" })
        XCTAssertEqual(outline.selectedRow, syncedPage1Row.row)

        // 选中第 2 页新增出来的项 bulk-file-10080
        let page2Entry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-file-10080" })
        outline.selectRowIndexes(IndexSet(integer: page2Entry.row), byExtendingSelection: false)
        pumpMainRunLoop(window: window)
        XCTAssertEqual(viewModel.selectedNodeID, "bulk-file-10080")
        XCTAssertEqual(viewModel.selectedNode?.name, "bulk-file-10080.bin")

        // 模型反向切换选中第 1 页和第 2 页节点，验证实窗选区实时同步
        viewModel.selectNode(id: "bulk-file-00002")
        pumpMainRunLoop(window: window)
        let expectedPage1 = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-file-00002" })
        XCTAssertEqual(outline.selectedRow, expectedPage1.row)

        viewModel.selectNode(id: "bulk-file-10100")
        pumpMainRunLoop(window: window)
        let expectedPage2 = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-file-10100" })
        XCTAssertEqual(outline.selectedRow, expectedPage2.row)

        print("[RadarLargeTreeVerify] test=nested_pagination_sync paginate_ms=\(String(format: "%.2f", paginateMs)) rows=\(outline.numberOfRows) materialized=\(countMaterializedRowItems(in: outline))")
    }

    @MainActor
    func testLargeTreeRealWindowDrilledRootPaginationAndTreemapInspectorConsistency() throws {
        let fixture = makeLargeSyntheticTree()
        let viewModel = RadarViewModel(rootNode: fixture.root)
        let mounted = try mountRealRadarWindow(viewModel: viewModel)
        let window = mounted.window
        let outline = mounted.outlineView
        defer {
            window.orderOut(nil)
            window.close()
        }

        viewModel.drillDown(to: "bulk-dir")
        pumpMainRunLoop(window: window)

        XCTAssertEqual(viewModel.breadcrumbStack.map(\.id), ["large-root", "bulk-dir"])
        XCTAssertEqual(outline.numberOfRows, RadarOutlineRowItem.defaultPageSize + 1)
        let nestedEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "nested-dir" })
        XCTAssertFalse(nestedEntry.item.hasMaterializedChildren)

        // 下钻状态下，parentRow === currentRootItem 的截断行点击加载下一页
        let noticeEntry = try XCTUnwrap(findLoadedRow(in: outline) { $0.isTruncationNotice })
        let clock = ContinuousClock()
        let start = clock.now
        outline.selectRowIndexes(IndexSet(integer: noticeEntry.row), byExtendingSelection: false)
        pumpMainRunLoop(window: window)
        let elapsed = clock.now - start
        let paginateMs = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        XCTAssertEqual(outline.numberOfRows, fixture.bulkChildCount)
        XCTAssertNil(findLoadedRow(in: outline) { $0.isTruncationNotice })
        XCTAssertEqual(viewModel.selectedNodeID, "nested-dir")
        XCTAssertEqual(outline.selectedRow, nestedEntry.row)

        // 选中第 2 页项并验证 Treemap、检视器源数据与大纲三端一致
        let page2Entry = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "bulk-file-10080" })
        outline.selectRowIndexes(IndexSet(integer: page2Entry.row), byExtendingSelection: false)
        pumpMainRunLoop(window: window)
        XCTAssertEqual(viewModel.selectedNodeID, "bulk-file-10080")
        XCTAssertEqual(viewModel.selectedNode?.name, "bulk-file-10080.bin")

        let treemapItems = viewModel.treemapItems(in: CGRect(x: 0, y: 0, width: 760, height: 320))
        XCTAssertEqual(treemapItems.count, fixture.bulkChildCount)
        XCTAssertTrue(treemapItems.contains { $0.nodeID == "bulk-file-10080" })

        // 模拟地图点击第 1 个大矩形（nested-dir）
        let topTile = try XCTUnwrap(treemapItems.first { $0.nodeID == "nested-dir" })
        let hit = try XCTUnwrap(
            TreemapLayoutEngine.hitTest(
                point: CGPoint(x: topTile.rect.midX, y: topTile.rect.midY),
                in: treemapItems
            )
        )
        viewModel.selectNode(id: hit.nodeID)
        pumpMainRunLoop(window: window)
        XCTAssertEqual(viewModel.selectedNodeID, "nested-dir")
        XCTAssertEqual(outline.selectedRow, nestedEntry.row)

        // 面包屑返回根目录应恢复为 3 行
        viewModel.navigateToBreadcrumb(nodeID: "large-root")
        pumpMainRunLoop(window: window)
        XCTAssertEqual(outline.numberOfRows, 3)

        print("[RadarLargeTreeVerify] test=drilled_root_pagination paginate_ms=\(String(format: "%.2f", paginateMs)) treemap_items=\(treemapItems.count)")
    }

    // MARK: - #63 隔离临时目录真实扫盘接入与 Quick Look 门禁实窗验收

    @MainActor
    private final class RecordingQuickLookPanelController: QuickLookPanelControlling {
        var presentCount = 0
        var closeCount = 0
        var reloadCount = 0
        weak var lastDataSource: (any QLPreviewPanelDataSource)?

        func present(dataSource: any QLPreviewPanelDataSource, delegate: any QLPreviewPanelDelegate) {
            presentCount += 1
            lastDataSource = dataSource
        }

        func reload() {
            reloadCount += 1
        }

        func close() {
            closeCount += 1
        }
    }

    private func findNode(named name: String, in node: RadarTreeNode) -> RadarTreeNode? {
        if node.name == name {
            return node
        }
        for child in node.children {
            if let matched = findNode(named: name, in: child) {
                return matched
            }
        }
        return nil
    }

    @MainActor
    func testIsolatedTempScanRealWindowHardLinkDeduplicationAndQuickLookGate() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("spaceguard-radar-63-\(UUID().uuidString)", isDirectory: true)
        let docsDir = tempRoot.appendingPathComponent("docs", isDirectory: true)
        let restrictedDir = tempRoot.appendingPathComponent("restricted", isDirectory: true)
        let lockedDir = restrictedDir.appendingPathComponent("locked-dir", isDirectory: true)

        try fm.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        defer {
            _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restrictedDir.path)
            _ = try? fm.removeItem(at: tempRoot)
        }

        let reportURL = docsDir.appendingPathComponent("report.txt")
        let hardlinkURL = docsDir.appendingPathComponent("report-hardlink.txt")
        let symlinkURL = docsDir.appendingPathComponent("alias-link")
        let driftURL = docsDir.appendingPathComponent("drift-target.txt")
        let secretInsideLockedURL = lockedDir.appendingPathComponent("secret.bin")

        let payload16K = Data(repeating: 0x5A, count: 16_384)
        let payload8K = Data(repeating: 0x3C, count: 8_192)
        try payload16K.write(to: reportURL, options: .atomic)
        try fm.linkItem(at: reportURL, to: hardlinkURL)
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: reportURL)
        try payload8K.write(to: driftURL, options: .atomic)
        try payload8K.write(to: secretInsideLockedURL, options: .atomic)

        // 制造可控权限受限目录以触发真实扫描覆盖缺口，并在 defer 中恢复权限清理
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)

        let viewModel = RadarViewModel()
        await viewModel.scanDirectory(at: tempRoot, scanner: ScannerActor())

        XCTAssertFalse(viewModel.isScanning)
        XCTAssertNil(viewModel.scanErrorMessage)
        let rootNode = try XCTUnwrap(viewModel.rootNode, "隔离临时目录扫盘后必须生成空间地图根节点")
        let coverage = try XCTUnwrap(viewModel.coverageSummary, "真实扫盘必须生成覆盖范围摘要")
        XCTAssertGreaterThan(coverage.deduplicatedAllocatedBytes, 0)
        XCTAssertGreaterThanOrEqual(coverage.symlinkSkippedCount, 1)

        // 若当前进程以普通非 root 权限运行，chmod 000 应产生覆盖缺口记录
        if geteuid() != 0 {
            XCTAssertFalse(coverage.isComplete)
            XCTAssertGreaterThan(coverage.inaccessibleCount, 0)
        }

        // 硬链接去重物理口径必须严格小于未去重原始路径之和
        let rawAllocated = try XCTUnwrap(rootNode.rawPathAllocatedBytes)
        XCTAssertGreaterThan(rawAllocated, rootNode.size.allocatedBytes, "同一文件存在 APFS 硬链接时，原始路径物理块之和必须大于硬链接去重口径")

        let mounted = try mountRealRadarWindow(viewModel: viewModel, mode: .scan)
        let window = mounted.window
        let outline = mounted.outlineView
        defer {
            window.orderOut(nil)
            window.close()
        }

        pumpMainRunLoop(window: window)
        XCTAssertEqual(outline.numberOfRows, rootNode.children.count)

        let docsNode = try XCTUnwrap(findNode(named: "docs", in: rootNode))
        let reportNode = try XCTUnwrap(findNode(named: "report.txt", in: rootNode))
        let symlinkNode = try XCTUnwrap(findNode(named: "alias-link", in: rootNode))
        let driftNode = try XCTUnwrap(findNode(named: "drift-target.txt", in: rootNode))

        // 1. 默认保守协调器（isSystemPanelEnabled == false，且缺少正面规范路径确认契约）必须 fail-closed
        let conservativeCoordinator = try XCTUnwrap(viewModel.quickLookCoordinator)
        XCTAssertFalse(conservativeCoordinator.isSystemPanelEnabled)
        viewModel.selectNode(id: reportNode.id)
        pumpMainRunLoop(window: window)
        viewModel.triggerQuickLookForSelected(using: conservativeCoordinator)
        XCTAssertEqual(viewModel.lastQuickLookDecision?.isAllowed, false)
        if case let .denied(reasons, _) = viewModel.lastQuickLookDecision {
            XCTAssertEqual(reasons, [.resolvedURLNotConfirmed])
        } else {
            XCTFail("缺少正面规范路径确认契约时必须返回 .resolvedURLNotConfirmed")
        }
        XCTAssertNil(conservativeCoordinator.currentPreviewURL)

        // 2. 注入假面板协调器与已知扫描路径正面确认：验证实时 POSIX 复核放行、目录/符号链接拦截、与磁盘 inode 漂移自动撤销
        let fakePanel = RecordingQuickLookPanelController()
        let confirmedPaths: Set<String> = [reportNode.path, driftNode.path]
        let activeCoordinator = QuickLookCoordinator(
            liveVerifier: ScannerQuickLookLiveVerifier(sampler: LocalPosixFileSystemSampler()) { path in
                confirmedPaths.contains(path) ? .confirmed(path) : .unconfirmed
            },
            isSystemPanelEnabled: true,
            panelController: fakePanel
        )
        viewModel.quickLookCoordinator = activeCoordinator

        // 实窗中下钻至 docs 目录，验证大纲与 Treemap 一致性
        viewModel.drillDown(to: docsNode.id)
        pumpMainRunLoop(window: window)
        XCTAssertEqual(viewModel.breadcrumbStack.map(\.id), [rootNode.id, docsNode.id])
        XCTAssertEqual(outline.numberOfRows, docsNode.children.count)

        // 选中 report.txt 并通过实窗大纲选中同步
        let reportRow = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == reportNode.id })
        outline.selectRowIndexes(IndexSet(integer: reportRow.row), byExtendingSelection: false)
        pumpMainRunLoop(window: window)
        XCTAssertEqual(viewModel.selectedNodeID, reportNode.id)

        let treemapItems = viewModel.treemapItems(in: CGRect(x: 0, y: 0, width: 700, height: 300))
        XCTAssertTrue(treemapItems.contains { $0.nodeID == reportNode.id })

        viewModel.triggerQuickLookForSelected(using: activeCoordinator)
        XCTAssertEqual(viewModel.lastQuickLookDecision?.isAllowed, true)
        XCTAssertEqual(fakePanel.presentCount, 1)
        XCTAssertEqual(activeCoordinator.numberOfPreviewItems(in: nil), 1)
        let deliveredItem = activeCoordinator.previewPanel(nil, previewItemAt: 0) as? URL
        XCTAssertEqual(deliveredItem?.standardizedFileURL, URL(fileURLWithPath: reportNode.path).standardizedFileURL)

        // 选中符号链接（非普通文件），门禁必须拒绝且自动清理先前激活的预览
        viewModel.selectNode(id: symlinkNode.id)
        pumpMainRunLoop(window: window)
        XCTAssertNil(activeCoordinator.currentPreviewURL)
        viewModel.triggerQuickLookForSelected(using: activeCoordinator)
        XCTAssertEqual(viewModel.lastQuickLookDecision?.isAllowed, false)
        XCTAssertNotNil(viewModel.lastQuickLookDecision?.denialMessage)
        XCTAssertEqual(fakePanel.presentCount, 1)

        // 选中 drift-target.txt 并先通过预览，再在磁盘原子替换为全新 inode 文件，验证实时复核撤销
        viewModel.selectNode(id: driftNode.id)
        pumpMainRunLoop(window: window)
        viewModel.triggerQuickLookForSelected(using: activeCoordinator)
        XCTAssertEqual(viewModel.lastQuickLookDecision?.isAllowed, true)
        XCTAssertEqual(fakePanel.presentCount, 2)

        let replacementURL = docsDir.appendingPathComponent("drift-replacement.tmp")
        try Data(repeating: 0x7E, count: 4_096).write(to: replacementURL, options: .atomic)
        _ = try fm.replaceItemAt(driftURL, withItemAt: replacementURL)

        let revalidated = try XCTUnwrap(activeCoordinator.revalidateActivePreview())
        if case .denied(let reasons, _) = revalidated {
            XCTAssertTrue(reasons.contains {
                if case .identityDrifted = $0 { return true }
                return false
            })
        } else {
            XCTFail("磁盘文件被替换导致 fileID 漂移后，实时复核必须拒绝并撤销预览")
        }
        XCTAssertNil(activeCoordinator.currentPreviewURL)
        XCTAssertGreaterThanOrEqual(fakePanel.closeCount, 2)

        // 面包屑返回根目录应恢复顶层行数并清理预览
        viewModel.navigateToBreadcrumb(nodeID: rootNode.id)
        pumpMainRunLoop(window: window)
        XCTAssertEqual(outline.numberOfRows, rootNode.children.count)

        print("[RadarTempScanVerify] inaccessible=\(coverage.inaccessibleCount) symlinks=\(coverage.symlinkSkippedCount) raw=\(rawAllocated) dedup=\(rootNode.size.allocatedBytes) ql_presents=\(fakePanel.presentCount) ql_closes=\(fakePanel.closeCount)")
    }

    // MARK: - 正式选定目录入口（不触发原生选择器或预览）

    @MainActor
    func testSelectedDirectoryMountsRealMapFromOwnTemporaryFixture() async throws {
        let fm = FileManager.default
        let parentPointer = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(parentPointer) }
        let parent = URL(fileURLWithPath: String(cString: parentPointer), isDirectory: true)
        let root = parent.appendingPathComponent("sg-selected-map-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 0x41, count: 16_384).write(to: root.appendingPathComponent("fixture.bin"))

        let model = RadarViewModel()
        XCTAssertNil(model.rootNode)
        XCTAssertFalse(model.isScanning)
        XCTAssertFalse(RadarMapPresentation.selectedDirectory.allowsFileActions)
        let task = try XCTUnwrap(model.acceptSelectedDirectory(root))
        await task.value

        XCTAssertEqual(model.selectedDirectoryPath, root.path)
        XCTAssertEqual(model.rootNode?.children.map(\.name), ["fixture.bin"])
        XCTAssertEqual(model.coverageSummary?.totalLogicalBytes, 16_384)
        XCTAssertEqual(model.coverageSummary?.isComplete, true)
        XCTAssertNil(model.selectedDirectoryNotice)

        let (window, outline) = try mountRealRadarWindow(viewModel: model, mode: .selectedDirectory)
        defer { window.close() }
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertEqual(outline.numberOfRows, 1)
        XCTAssertNil(model.quickLookCoordinator)

        let observedColumn = try XCTUnwrap(outline.tableColumns.first { $0.identifier.rawValue == "radar.col.firstSeen" })
        XCTAssertEqual(observedColumn.title, "本次观察")
        let node = try XCTUnwrap(model.rootNode?.children.first)
        let observed = try XCTUnwrap(node.observedInCurrentScanAt)
        let item = try XCTUnwrap(outline.item(atRow: 0))
        let cell = try XCTUnwrap(outline.delegate?.outlineView?(outline, viewFor: observedColumn, item: item) as? NSTableCellView)
        XCTAssertEqual(cell.textField?.stringValue, RadarFormatting.formatTimestamp(observed))
        let inspector = RadarEvidenceInspectorView(
            selectedNode: node, quickLookDecision: nil, isEnglish: false, onTriggerQuickLook: {}, onDrillDown: { _ in },
            showsFileEvidence: false, lastTimestamp: .currentObservation
        )
        XCTAssertEqual(inspector.timestampRows(for: node).last?.label, observedColumn.title)
        XCTAssertEqual(inspector.timestampRows(for: node).last?.value, cell.textField?.stringValue)
    }

    @MainActor
    func testSelectedDirectoryObservationNeverUsesHistoricalOrInvalidTimes() async throws {
        let model = RadarViewModel()
        let url = URL(fileURLWithPath: "/sg-fixture-timestamps")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let observedAt = date.addingTimeInterval(5)
        let historical = date.addingTimeInterval(-200)
        let created = date.addingTimeInterval(-400)
        func fixture(_ name: String, id: UInt64, lastSeenAt: Date, permission: PermissionState) -> ScannedEntry {
            ScannedEntry(
                node: FileNode(name: name, path: url.path + "/" + name,
                               identity: .init(volumeID: 1, fileID: id), fileType: .regularFile, size: .zero,
                               timestamps: .init(createdAt: created, firstSeenAt: historical),
                               lastSeenAt: lastSeenAt, permissionState: permission),
                linkCount: 1, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .unknown
            )
        }
        let result = selectedDirectoryResult(path: url.path, additional: [
            fixture("observed", id: 5, lastSeenAt: observedAt, permission: .accessible),
            fixture("outside-scan", id: 6, lastSeenAt: historical, permission: .accessible),
            fixture("missing-identity", id: 0, lastSeenAt: observedAt, permission: .accessible),
            fixture("permission-unverified", id: 7, lastSeenAt: observedAt, permission: .unknown),
        ], duration: 10)
        let work = try XCTUnwrap(model.acceptSelectedDirectory(url) { _ in { _ in result } })
        await work.value

        let root = try XCTUnwrap(model.rootNode)
        let known = try XCTUnwrap(root.children.first { $0.name == "observed" })
        let unknownNodes = root.children.filter { $0.id != known.id }
        XCTAssertEqual(known.timestamps.firstSeenAt, historical)
        XCTAssertEqual(known.observedInCurrentScanAt, observedAt)
        XCTAssertTrue(unknownNodes.allSatisfy { $0.observedInCurrentScanAt == nil })
        XCTAssertEqual(unknownNodes.count, 3)
        let inspector = RadarEvidenceInspectorView(
            selectedNode: known, quickLookDecision: nil, isEnglish: true, onTriggerQuickLook: {}, onDrillDown: { _ in },
            showsFileEvidence: false, lastTimestamp: .currentObservation
        )
        let rows = inspector.timestampRows(for: known)
        XCTAssertEqual(rows.map(\.label), ["Created", "Modified", "Accessed", "Observed This Scan"])
        XCTAssertEqual(rows.first?.value, RadarFormatting.formatTimestamp(created))
        XCTAssertEqual(rows.last?.value, RadarFormatting.formatTimestamp(observedAt))
        for node in unknownNodes { XCTAssertEqual(inspector.timestampRows(for: node).last?.value, "Unknown") }

        let legacy = RadarEvidenceInspectorView(
            selectedNode: known, quickLookDecision: nil, isEnglish: true, onTriggerQuickLook: {}, onDrillDown: { _ in }
        )
        XCTAssertEqual(legacy.timestampRows(for: known).last?.label, "First Seen")
        XCTAssertEqual(legacy.timestampRows(for: known).last?.value, RadarFormatting.formatTimestamp(historical))
        XCTAssertNil(RadarTreeNode.buildTree(from: result)?.children.first { $0.name == "observed" }?.observedInCurrentScanAt)
    }

    @MainActor
    func testSelectedDirectorySerializesReplacementAndIgnoresLateProgress() async throws {
        let model = RadarViewModel()
        let first = URL(fileURLWithPath: "/sg-fixture-first")
        let middle = URL(fileURLWithPath: "/sg-fixture-middle")
        let newest = URL(fileURLWithPath: "/sg-fixture-newest")
        let firstResult = selectedDirectoryResult(path: first.path)
        let middleResult = selectedDirectoryResult(path: middle.path)
        let newestResult = selectedDirectoryResult(path: newest.path)
        let firstGate = SelectedDirectoryTestGate()
        let newestGate = SelectedDirectoryTestGate()
        let unexpectedMiddle = SelectedDirectoryTestGate()

        let pump = try XCTUnwrap(model.acceptSelectedDirectory(first) { _ in
            { progress in
                await firstGate.hold()
                await progress(Self.selectedDirectoryProgress(path: first.path))
                return firstResult
            }
        })
        defer {
            Task { await firstGate.release(); await newestGate.release() }
        }
        let startedFirst = await firstGate.waitUntilStarted()
        XCTAssertTrue(startedFirst)
        guard startedFirst else { return }

        model.cancelSelectedDirectoryScan()
        XCTAssertEqual(model.selectedDirectoryNotice, .cancelled)
        XCTAssertFalse(model.isScanning)
        XCTAssertNil(model.scanProgress)
        XCTAssertNil(model.rootNode)

        model.acceptSelectedDirectory(middle) { _ in
            { _ in
                await unexpectedMiddle.release()
                return middleResult
            }
        }
        model.acceptSelectedDirectory(newest) { _ in
            { _ in
                await newestGate.hold()
                return newestResult
            }
        }
        let newestStartedEarly = await newestGate.didStart
        XCTAssertFalse(newestStartedEarly)
        XCTAssertEqual(model.selectedDirectoryPath, newest.path)
        XCTAssertNil(model.rootNode)

        await firstGate.release()
        let newestStarted = await newestGate.waitUntilStarted()
        XCTAssertTrue(newestStarted)
        guard newestStarted else { return }
        let ranMiddle = await unexpectedMiddle.didRelease
        XCTAssertFalse(ranMiddle)
        XCTAssertNil(model.scanProgress, "已取消旧任务的迟到进度不应污染后续任务")
        XCTAssertNil(model.rootNode)
        XCTAssertTrue(model.isScanning)

        await newestGate.release()
        await pump.value
        XCTAssertFalse(model.isScanning)
        XCTAssertEqual(model.rootNode?.path, newest.path)
        XCTAssertNil(model.selectedDirectoryNotice)
    }

    @MainActor
    func testSelectedDirectoryPartialCoveragePickerCancelAndFailureStayDistinct() async throws {
        enum FixtureFailure: Error { case unavailable }
        let model = RadarViewModel()
        let partial = URL(fileURLWithPath: "/sg-fixture-partial")
        let unavailable = URL(fileURLWithPath: "/sg-fixture-unavailable")
        let result = selectedDirectoryResult(path: partial.path, partial: true)
        let work = try XCTUnwrap(model.acceptSelectedDirectory(partial) { _ in { _ in result } })
        await work.value

        let banner = try XCTUnwrap(model.coverageSummary)
        XCTAssertFalse(banner.isComplete)
        XCTAssertTrue(banner.selectedDirectoryBanner(isEnglish: false).contains("不是目录总量"))
        XCTAssertEqual(model.rootNode?.path, partial.path)
        XCTAssertNil(model.acceptSelectedDirectory(nil))
        XCTAssertEqual(model.rootNode?.path, partial.path)
        XCTAssertEqual(model.coverageSummary, banner)

        let failed = try XCTUnwrap(model.acceptSelectedDirectory(unavailable) { _ in
            { _ in throw FixtureFailure.unavailable }
        })
        XCTAssertNil(model.rootNode)
        XCTAssertNil(model.coverageSummary)
        await failed.value
        XCTAssertEqual(model.selectedDirectoryNotice, .unavailable)
        XCTAssertEqual(model.selectedDirectoryPath, unavailable.path)
        XCTAssertFalse(model.isScanning)
        XCTAssertNil(model.rootNode)
        XCTAssertNil(model.coverageSummary)

        let denied = URL(fileURLWithPath: "/sg-fixture-denied")
        XCTAssertNil(model.acceptSelectedDirectory(denied) { _ in
            throw SpaceGuardError.permissionDenied(path: denied.path, errnoCode: EACCES)
        })
        XCTAssertEqual(model.selectedDirectoryNotice, .permissionDenied)
        XCTAssertEqual(model.selectedDirectoryPath, denied.path)
        XCTAssertFalse(model.isScanning)
        XCTAssertNil(model.rootNode)
    }

    private nonisolated static func selectedDirectoryProgress(path: String) -> ScanProgress {
        ScanProgress(
            scannedCount: 1, inaccessibleCount: 0, datalessCount: 0,
            datalessSkippedCount: 0, datalessUnknownCount: 0, volumeBoundaryCount: 0,
            symlinkSkippedCount: 0, uniquePhysicalBytes: 0, logicalBytes: 0, currentPath: path
        )
    }

    private func selectedDirectoryResult(
        path: String, partial: Bool = false, additional: [ScannedEntry] = [], duration: TimeInterval = 0
    ) -> ScanResult {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let root = ScannedEntry(
            node: FileNode(
                name: URL(fileURLWithPath: path).lastPathComponent, path: path,
                identity: FileIdentity(volumeID: 1, fileID: 1), fileType: .directory,
                size: .zero, timestamps: TimestampSet(firstSeenAt: date),
                lastSeenAt: date, permissionState: .accessible
            ),
            linkCount: 1, isDuplicateHardLink: false, datalessState: .local, cloneStatus: .unknown
        )
        return ScanResult(
            scanID: nil, rootPath: path, rootVolumeID: 1, status: .completed,
            coverageScope: partial ? .partialWithGaps : .complete,
            coverageReasons: partial ? [.hasInaccessiblePaths] : [],
            startedAt: date, finishedAt: date.addingTimeInterval(duration), entries: [root] + additional, snapshots: [], gaps: [],
            totalLogicalBytes: 0, deduplicatedAllocatedBytes: 0, estimatedReclaimableBytes: nil,
            knownReclaimableBytes: 0, hasUnknownReclaimableItems: partial,
            inaccessibleCount: partial ? 1 : 0, datalessFileCount: 0, datalessSkippedCount: 0,
            datalessUnknownCount: 0, volumeBoundaryCount: 0, symlinkSkippedCount: 0,
            zeroByteFileCount: 0, hardLinkDuplicateCount: 0
        )
    }

    private actor SelectedDirectoryTestGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var didStart = false
        private(set) var didRelease = false

        func hold() async {
            didStart = true
            guard !didRelease else { return }
            let safeguard = Task.detached {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                await self.release()
            }
            defer { safeguard.cancel() }
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilStarted() async -> Bool {
            let deadline = ContinuousClock().now + .seconds(1)
            while !didStart && ContinuousClock().now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return didStart
        }

        func release() {
            didRelease = true
            continuation?.resume()
            continuation = nil
        }
    }

}

extension RadarLayoutTests {
    @MainActor
    func testCompactEvidenceUsesSelectedDirectoryAndWideInspectorEvidence() throws {
        let root = makeSyntheticTree()
        let model = RadarViewModel(rootNode: root)
        let selected = SpaceRadarMapView(viewModel: model, mode: .selectedDirectory)
        let scan = SpaceRadarMapView(viewModel: model, mode: .scan)

        XCTAssertFalse(RadarMapPresentation.selectedDirectory.allowsFileActions)
        XCTAssertNil(scan.compactEvidenceSelection(at: 729))
        XCTAssertNil(selected.compactEvidenceSelection(at: 730))
        XCTAssertNil(selected.compactEvidenceSelection(at: .infinity))
        let first = try XCTUnwrap(selected.compactEvidenceSelection(at: 729))
        let inspector = selected.evidenceInspector(for: first)
        XCTAssertEqual(inspector.selectedNode, first)
        let timestamps = inspector.timestampRows(for: first)
        XCTAssertEqual(timestamps.count, 4)
        XCTAssertEqual(timestamps.last?.label, "本次观察")
        XCTAssertEqual(timestamps.last?.value, "未知")

        let differentSizes = makeFileNode(id: "compact-file", name: "file.bin", path: "/synthetic/file.bin",
                                          allocatedBytes: 4_096, logicalBytes: 16_384)
        let replacement = makeFileNode(id: "compact-root", name: "Synthetic", path: "/synthetic",
                                       allocatedBytes: 4_096, entryType: .directory, children: [differentSizes])
        model.loadTree(replacement)
        let second = try XCTUnwrap(selected.compactEvidenceSelection(at: 620))
        XCTAssertEqual(second, differentSizes)
        XCTAssertEqual(selected.evidenceInspector(for: second).selectedNode?.size.logicalBytes, 16_384)
        XCTAssertEqual(selected.evidenceInspector(for: second).selectedNode?.size.allocatedBytes, 4_096)
        let oldIdentity = selected.compactEvidenceIdentity(root: replacement, selection: second)
        model.loadTree(replacement)
        XCTAssertNotEqual(oldIdentity, selected.compactEvidenceIdentity(root: replacement, selection: second))
        model.selectNode(id: nil)
        XCTAssertNil(selected.compactEvidenceSelection(at: 620))
        XCTAssertNil(model.quickLookCoordinator)
        model.loadTree(nil)
        XCTAssertNil(selected.compactEvidenceSelection(at: 620))
    }

    @MainActor
    func testCompactEvidenceRadarMountsNarrowAndWideWithoutActivation() throws {
        let root = makeSyntheticTree()
        let model = RadarViewModel(rootNode: root)
        let (narrow, narrowOutline) = try mountRealRadarWindow(viewModel: model, mode: .selectedDirectory, width: 620)
        defer { narrow.close() }
        XCTAssertLessThan(narrow.contentView?.bounds.width ?? .infinity, 730)
        XCTAssertFalse(narrow.isVisible || narrow.isKeyWindow)
        XCTAssertGreaterThan(narrowOutline.numberOfRows, 0)

        let (wide, wideOutline) = try mountRealRadarWindow(viewModel: model, mode: .selectedDirectory)
        defer { wide.close() }
        XCTAssertGreaterThanOrEqual(wide.contentView?.bounds.width ?? 0, 730)
        XCTAssertFalse(wide.isVisible || wide.isKeyWindow)
        let observed = try XCTUnwrap(wideOutline.tableColumns.first { $0.identifier.rawValue == "radar.col.firstSeen" })
        XCTAssertEqual(observed.title, "本次观察")
        XCTAssertNil(model.quickLookCoordinator)
    }
}

extension RadarLayoutTests {
    @MainActor
    func testSelectedDirectoryOutlineReturnDrillsDownWithoutWindowActivation() throws {
        let model = RadarViewModel(rootNode: makeSyntheticTree())
        let (window, outline) = try mountRealRadarWindow(viewModel: model, mode: .selectedDirectory, width: 620)
        defer { window.close() }
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        XCTAssertNil(outline.onSpaceKeyPressed)

        let folder = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "projects-dir" })
        let file = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "cache-file" })
        let originalRoot = model.currentRootNode?.id

        outline.deselectAll(nil)
        try pressOutlineReturn(outline)
        XCTAssertEqual(model.currentRootNode?.id, originalRoot)
        outline.selectRowIndexes(IndexSet(integer: file.row), byExtendingSelection: false)
        try pressOutlineReturn(outline)
        XCTAssertEqual(model.currentRootNode?.id, originalRoot)

        outline.selectRowIndexes(IndexSet(integer: folder.row), byExtendingSelection: false)
        try pressOutlineReturn(outline, modifiers: [.command])
        XCTAssertEqual(model.currentRootNode?.id, originalRoot)
        try pressOutlineReturn(outline)
        XCTAssertEqual(model.currentRootNode?.id, "projects-dir")

        pumpMainRunLoop(window: window)
        let nested = try XCTUnwrap(findLoadedRow(in: outline) { $0.node.id == "build-dir" })
        outline.selectRowIndexes(IndexSet(integer: nested.row), byExtendingSelection: false)
        try pressOutlineReturn(outline, keyCode: 76, modifiers: .numericPad)
        XCTAssertEqual(model.currentRootNode?.id, "build-dir")
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        XCTAssertNil(model.quickLookCoordinator)
    }

    @MainActor
    func testOutlineKeyboardDrillDownSkipsPagingRowsAndPreservesExample() throws {
        let model = RadarViewModel(rootNode: makeLargeSyntheticTree().root)
        let (selectedWindow, selectedOutline) = try mountRealRadarWindow(viewModel: model, mode: .selectedDirectory)
        defer { selectedWindow.close() }
        let bulk = try XCTUnwrap(findLoadedRow(in: selectedOutline) { $0.node.id == "bulk-dir" })
        selectedOutline.expandItem(bulk.item)
        pumpMainRunLoop(window: selectedWindow)
        let sentinel = try XCTUnwrap(findLoadedRow(in: selectedOutline) { $0.isTruncationNotice })
        let coordinator = try XCTUnwrap(selectedOutline.delegate as? RadarOutlineViewRepresentable.Coordinator)
        let previousRoot = model.currentRootNode?.id
        let rowCount = selectedOutline.numberOfRows
        // AppKit 选中提示行会先触发既有分页；直接核对真实已挂载提示行不会另触下钻。
        XCTAssertFalse(coordinator.drillDownFromKeyboard(at: sentinel.row))
        XCTAssertFalse(coordinator.drillDownFromKeyboard(at: rowCount))
        XCTAssertEqual(selectedOutline.numberOfRows, rowCount)
        XCTAssertEqual(model.currentRootNode?.id, previousRoot)
        XCTAssertFalse(selectedWindow.isVisible)
    }

    @MainActor
    private func pressOutlineReturn(
        _ outline: RadarSpaceOutlineView, keyCode: UInt16 = 36, modifiers: NSEvent.ModifierFlags = []
    ) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: keyCode
        ))
        // 仅在当前测试进程投递给已挂载的原生视图，不发送全局事件或抢占系统焦点。
        outline.keyDown(with: event)
    }

    func testTreemapEmptyStateCopyMatchesLocaleAndAccessibleSummaryStaysBounded() {
        let zhCopy = TreemapCanvasView.emptyStateCopy(locale: Locale(identifier: "zh-Hans"))
        let enCopy = TreemapCanvasView.emptyStateCopy(locale: Locale(identifier: "en"))
        XCTAssertEqual(zhCopy.title, "当前目录无可绘制占用条目")
        XCTAssertEqual(zhCopy.description, "仅展示物理占用大于 0 字节的目录或文件。")
        XCTAssertEqual(enCopy.title, "No drawable items in this folder")
        XCTAssertEqual(enCopy.description, "Only folders or files with physical usage above 0 bytes are shown.")

        let zhSummary = TreemapCanvasView.accessibleSummary(items: [], locale: Locale(identifier: "zh-Hans"))
        let enSummary = TreemapCanvasView.accessibleSummary(items: [], locale: Locale(identifier: "en"))
        XCTAssertTrue(zhSummary.contains("当前地图没有绘制条目"))
        XCTAssertTrue(enSummary.contains("No visible items in this map"))
    }

    func testBreadcrumbBarAccessibilityPathSummaryReflectsHierarchy() {
        XCTAssertEqual(TreemapBreadcrumbBar.accessibilityPathSummary(breadcrumbs: [], isEnglish: false), "根目录")
        XCTAssertEqual(TreemapBreadcrumbBar.accessibilityPathSummary(breadcrumbs: [], isEnglish: true), "Root")

        let root = makeSyntheticTree()
        XCTAssertEqual(TreemapBreadcrumbBar.accessibilityPathSummary(breadcrumbs: [root], isEnglish: false), root.name)
        if let firstDir = root.children.first(where: { $0.isDirectory }) {
            let expected = "\(root.name) / \(firstDir.name)"
            XCTAssertEqual(
                TreemapBreadcrumbBar.accessibilityPathSummary(breadcrumbs: [root, firstDir], isEnglish: true),
                expected
            )
            XCTAssertEqual(
                TreemapBreadcrumbBar.accessibilityPathSummary(breadcrumbs: [root, firstDir], isEnglish: false),
                expected
            )
        }
    }

    @MainActor
    func testRadarOutlineViewUpdatesLocalizedAccessibilityLabelAndKeepsQuickLookDisabled() throws {
        let model = RadarViewModel(rootNode: makeSyntheticTree())
        let (window, outline) = try mountRealRadarWindow(viewModel: model, mode: .selectedDirectory)
        defer { window.close() }

        XCTAssertEqual(outline.accessibilityIdentifier(), "radar.outline.tree")
        RadarOutlineViewRepresentable.applyAccessibility(to: outline, isEnglish: false)
        XCTAssertEqual(outline.accessibilityLabel(), "空间目录树")
        RadarOutlineViewRepresentable.applyAccessibility(to: outline, isEnglish: true)
        XCTAssertEqual(outline.accessibilityLabel(), "Space directory tree")
        RadarOutlineViewRepresentable.applyAccessibility(to: outline, isEnglish: false)
        XCTAssertEqual(outline.accessibilityLabel(), "空间目录树")
        XCTAssertNil(outline.onSpaceKeyPressed, "选定目录只读模式不得开启 Quick Look 空格触发")

        let spaceEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        outline.keyDown(with: spaceEvent)
        XCTAssertNil(model.lastQuickLookDecision)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testSelectedDirectoryEntryPresentationAndOffscreenMountStayReadOnly() throws {
        let zhLocalization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let enLocalization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .en),
            catalog: LocalizedCatalog.load()
        )
        let idleModel = RadarViewModel()
        let zhView = SpaceRadarMapView(viewModel: idleModel, localization: zhLocalization, mode: .selectedDirectory)
        let enView = SpaceRadarMapView(viewModel: idleModel, localization: enLocalization, mode: .selectedDirectory)

        XCTAssertFalse(zhView.selectedDirectoryEntryPresentation.allowsFileActions)
        XCTAssertEqual(zhView.selectedDirectoryEntryPresentation.actionTitle, "选择目录只读扫描")
        XCTAssertEqual(zhView.selectedDirectoryEntryPresentation.emptyTitle, "尚未加载空间扫描结果")
        XCTAssertNil(zhView.selectedDirectoryEntryPresentation.statusNotice)

        XCTAssertFalse(enView.selectedDirectoryEntryPresentation.allowsFileActions)
        XCTAssertEqual(enView.selectedDirectoryEntryPresentation.actionTitle, "Choose Directory & Scan")
        XCTAssertEqual(enView.selectedDirectoryEntryPresentation.emptyTitle, "No Scan Loaded")
        XCTAssertNil(enView.selectedDirectoryEntryPresentation.statusNotice)

        XCTAssertEqual(SpaceRadarMapView.selectedDirectoryStatusNotice(for: .cancelled, isEnglish: false), "扫描已取消。")
        XCTAssertEqual(SpaceRadarMapView.selectedDirectoryStatusNotice(for: .cancelled, isEnglish: true), "Scan cancelled.")
        XCTAssertTrue(
            try XCTUnwrap(SpaceRadarMapView.selectedDirectoryStatusNotice(for: .permissionDenied, isEnglish: false))
                .contains("没有所选目录的读取权限")
        )
        XCTAssertTrue(
            try XCTUnwrap(SpaceRadarMapView.selectedDirectoryStatusNotice(for: .permissionDenied, isEnglish: true))
                .contains("No read access")
        )
        XCTAssertTrue(
            try XCTUnwrap(SpaceRadarMapView.selectedDirectoryStatusNotice(for: .unavailable, isEnglish: false))
                .contains("无法读取所选目录")
        )
        XCTAssertTrue(
            try XCTUnwrap(SpaceRadarMapView.selectedDirectoryStatusNotice(for: .unavailable, isEnglish: true))
                .contains("Could not read")
        )

        let treeModel = RadarViewModel(rootNode: makeSyntheticTree())
        let (window, _) = try mountRealRadarWindow(viewModel: treeModel, mode: .selectedDirectory)
        defer { window.close() }
        treeModel.drillDown(to: "projects-dir")
        XCTAssertEqual(treeModel.currentRootNode?.id, "projects-dir")
        treeModel.navigateUp()
        XCTAssertEqual(treeModel.currentRootNode?.id, "root")
        XCTAssertFalse(treeModel.isScanning)
        XCTAssertNil(treeModel.lastQuickLookDecision)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testScannerQuickLookLiveVerifierFailClosesOnEmptyOrMismatchedCanonicalPath() {
        final class CanonicalStubSampler: FileSystemSampling, @unchecked Sendable {
            private let lock = NSLock()
            private var canonicalResult: String
            private var metadataResult: PosixSampledMetadata
            private(set) var samplerCanonicalizeCallCount = 0
            private(set) var sampleCallCount = 0

            init(canonicalResult: String, metadataResult: PosixSampledMetadata) {
                self.canonicalResult = canonicalResult
                self.metadataResult = metadataResult
            }

            func reset(canonical: String, metadata: PosixSampledMetadata) {
                lock.lock()
                defer { lock.unlock() }
                canonicalResult = canonical
                metadataResult = metadata
                samplerCanonicalizeCallCount = 0
                sampleCallCount = 0
            }

            func canonicalizeRootPath(_ path: String) -> String {
                lock.lock()
                defer { lock.unlock() }
                samplerCanonicalizeCallCount += 1
                return canonicalResult
            }

            func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError> {
                lock.lock()
                defer { lock.unlock() }
                sampleCallCount += 1
                return .success(metadataResult)
            }

            func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError> {
                .success([])
            }

            func volumeUUID(for path: String) -> UUID? { nil }
        }

        final class ResolverProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var nextResult: CanonicalPathConfirmation
            private(set) var callCount = 0

            init(_ initial: CanonicalPathConfirmation) {
                self.nextResult = initial
            }

            func reset(_ next: CanonicalPathConfirmation) {
                lock.lock()
                defer { lock.unlock() }
                nextResult = next
                callCount = 0
            }

            func resolve(_ path: String) -> CanonicalPathConfirmation {
                lock.lock()
                defer { lock.unlock() }
                callCount += 1
                return nextResult
            }
        }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let basePath = "/Users/test/live-check.txt"
        let baseIdentity = FileIdentity(volumeID: 1, fileID: 9001)

        func makeNode(path: String = basePath) -> RadarTreeNode {
            RadarTreeNode(
                id: "ql-node",
                identity: baseIdentity,
                name: "live-check.txt",
                path: path,
                entryType: .regularFile,
                size: SizeMetrics(logicalBytes: 4096, allocatedBytes: 4096),
                timestamps: TimestampSet(firstSeenAt: now),
                permissionState: .accessible,
                datalessState: .local,
                cloneStatus: .exclusive,
                isResolvedFileURLConfirmed: true
            )
        }

        func makeMetadata(
            path: String = basePath,
            identity: FileIdentity = baseIdentity,
            fileType: FileEntryType = .regularFile,
            permissionState: PermissionState = .accessible,
            datalessState: DatalessState = .local
        ) -> PosixSampledMetadata {
            PosixSampledMetadata(
                path: path,
                name: "live-check.txt",
                identity: identity,
                fileType: fileType,
                logicalBytes: 4096,
                allocatedBytes: 4096,
                linkCount: 1,
                timestamps: TimestampSet(firstSeenAt: now),
                flags: 0,
                datalessState: datalessState,
                cloneStatus: .exclusive,
                permissionState: permissionState
            )
        }

        let sampler = CanonicalStubSampler(canonicalResult: basePath, metadataResult: makeMetadata())

        // 1. 默认构造缺少正面确认契约时必须 fail-closed，即使 sampler 返回相同字符串也不能放行
        let defaultVerifier = ScannerQuickLookLiveVerifier(sampler: sampler)
        guard case let .denied(defaultReasons, defaultSummary) = defaultVerifier.verify(node: makeNode()) else {
            return XCTFail("默认构造缺少正面确认契约时必须拒绝")
        }
        XCTAssertEqual(defaultReasons, [.resolvedURLNotConfirmed])
        XCTAssertEqual(defaultSummary, QuickLookDenialReason.resolvedURLNotConfirmed.localizedReason)
        XCTAssertEqual(sampler.samplerCanonicalizeCallCount, 0)
        XCTAssertEqual(sampler.sampleCallCount, 0)

        let resolver = ResolverProbe(.confirmed(basePath))
        let verifier = ScannerQuickLookLiveVerifier(sampler: sampler) { resolver.resolve($0) }

        // 2. 结构不规范（..、.、双斜杠、末尾斜杠、空字符、控制字符）必须在任何解析或采样前拒绝
        let malformedPaths = [
            "/Users/test/../live-check.txt",
            "/Users/test/./live-check.txt",
            "/Users/test//live-check.txt",
            "/Users/test/live-check.txt/",
            "/Users/test/live\0check.txt",
            "/Users/test/live\ncheck.txt"
        ]
        for malformed in malformedPaths {
            sampler.reset(canonical: malformed, metadata: makeMetadata(path: malformed))
            resolver.reset(.confirmed(malformed))
            guard case let .denied(reasons, _) = verifier.verify(node: makeNode(path: malformed)) else {
                return XCTFail("不规范路径(\(malformed))必须拒绝")
            }
            XCTAssertEqual(reasons, [.resolvedURLNotConfirmed])
            XCTAssertEqual(resolver.callCount, 0)
            XCTAssertEqual(sampler.samplerCanonicalizeCallCount, 0)
            XCTAssertEqual(sampler.sampleCallCount, 0)
        }

        // 3. 显式返回 .unconfirmed 时必须在采样前拒绝
        sampler.reset(canonical: basePath, metadata: makeMetadata())
        resolver.reset(.unconfirmed)
        guard case let .denied(unconfirmedReasons, _) = verifier.verify(node: makeNode()) else {
            return XCTFail(".unconfirmed 必须拒绝")
        }
        XCTAssertEqual(unconfirmedReasons, [.resolvedURLNotConfirmed])
        XCTAssertEqual(resolver.callCount, 1)
        XCTAssertEqual(sampler.sampleCallCount, 0)

        // 4. 显式返回 .confirmed 但为空或路径不一致（含未记录的系统别名）必须在采样前拒绝
        for mismatched in ["", "/Users/test/other.txt", "/private/Users/test/live-check.txt"] {
            sampler.reset(canonical: mismatched, metadata: makeMetadata())
            resolver.reset(.confirmed(mismatched))
            guard case let .denied(reasons, summary) = verifier.verify(node: makeNode()) else {
                return XCTFail("规范路径不一致(\(mismatched))必须拒绝")
            }
            XCTAssertEqual(reasons, [.resolvedURLNotConfirmed])
            XCTAssertEqual(summary, QuickLookDenialReason.resolvedURLNotConfirmed.localizedReason)
            XCTAssertEqual(resolver.callCount, 1)
            XCTAssertEqual(sampler.sampleCallCount, 0)
        }

        // 5. 规范路径已正面确认且一致，但 sampleMetadata 返回的 live.path 不一致
        sampler.reset(canonical: basePath, metadata: makeMetadata(path: "/Users/test/swapped.txt"))
        resolver.reset(.confirmed(basePath))
        guard case let .denied(swappedReasons, _) = verifier.verify(node: makeNode()) else {
            return XCTFail("live.path 不一致必须拒绝")
        }
        XCTAssertEqual(swappedReasons, [.resolvedURLNotConfirmed])
        XCTAssertEqual(resolver.callCount, 1)
        XCTAssertEqual(sampler.sampleCallCount, 1)

        // 6. 规范路径已正面确认且元数据匹配时放行；默认协调器仍保守禁用系统面板
        sampler.reset(canonical: basePath, metadata: makeMetadata())
        resolver.reset(.confirmed(basePath))
        let allowed = verifier.verify(node: makeNode())
        XCTAssertEqual(allowed, .allowed(url: URL(fileURLWithPath: basePath, isDirectory: false)))
        XCTAssertEqual(resolver.callCount, 1)
        XCTAssertEqual(sampler.sampleCallCount, 1)

        let conservativeCoordinator = QuickLookCoordinator(liveVerifier: verifier)
        XCTAssertFalse(conservativeCoordinator.isSystemPanelEnabled)
        XCTAssertTrue(conservativeCoordinator.previewIfAllowed(makeNode()).isAllowed)
        XCTAssertNil(conservativeCoordinator.currentPreviewURL)

        // 7. 规范路径一致时，既有实时元数据拒绝原因保持准确
        let driftedIdentity = FileIdentity(volumeID: 1, fileID: 9999)
        let failureCases: [(PosixSampledMetadata, QuickLookDenialReason)] = [
            (makeMetadata(fileType: .symbolicLink), .notRegularFile(.symbolicLink)),
            (makeMetadata(datalessState: .dataless), .notLocallyResident(.dataless)),
            (makeMetadata(permissionState: .denied), .permissionNotAccessible(.denied)),
            (makeMetadata(identity: driftedIdentity), .identityDrifted(expected: baseIdentity, actual: driftedIdentity))
        ]
        for (metadata, expectedReason) in failureCases {
            sampler.reset(canonical: basePath, metadata: metadata)
            resolver.reset(.confirmed(basePath))
            guard case let .denied(reasons, summary) = verifier.verify(node: makeNode()) else {
                return XCTFail("应返回拒绝原因 \(expectedReason)")
            }
            XCTAssertEqual(reasons, [expectedReason])
            XCTAssertEqual(summary, expectedReason.localizedReason)
            XCTAssertEqual(resolver.callCount, 1)
            XCTAssertEqual(sampler.sampleCallCount, 1)
        }
    }
}
