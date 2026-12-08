import CoreGraphics
import Foundation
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

        let coordinator = QuickLookCoordinator(liveVerifier: ScannerQuickLookLiveVerifier(sampler: sampler))

        // 初审通过
        let initialDecision = coordinator.previewIfAllowed(exactNode)
        XCTAssertTrue(initialDecision.isAllowed)
        XCTAssertNotNil(coordinator.currentPreviewURL)
        XCTAssertEqual(coordinator.numberOfPreviewItems(in: nil), 1)

        // 在系统回调 previewItemAt 前，文件漂移为云占位且 inode 发生变化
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

        // 系统数据源回调时必须立即撤销并拒绝交付
        XCTAssertNil(coordinator.previewPanel(nil, previewItemAt: 0))
        XCTAssertNil(coordinator.currentPreviewURL)
        XCTAssertEqual(coordinator.numberOfPreviewItems(in: nil), 0)
        XCTAssertEqual(coordinator.lastDecision?.isAllowed, false)
    }
}
