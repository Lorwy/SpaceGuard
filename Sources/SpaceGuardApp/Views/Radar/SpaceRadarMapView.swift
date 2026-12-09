import AppKit
import Observation
import SpaceGuardScanner
import SwiftUI

/// 全盘空间地图状态控制器（支持注入合成目录树或连接 `#3 ScannerActor` 扫描结果）。
@MainActor
@Observable
public final class RadarViewModel {
    /// 注入或扫描生成的完整只读目录树根节点
    public private(set) var rootNode: RadarTreeNode?

    /// `#3` 扫盘覆盖范围摘要（未扫描或仅注入合成树时为 `nil`）
    public private(set) var coverageSummary: RadarScanCoverageSummary?

    /// 当前下钻面包屑栈（首元素为根，末元素为当前展示目录）
    public private(set) var breadcrumbStack: [RadarTreeNode]

    /// 当前选中的节点 ID
    public var selectedNodeID: String?

    /// 最近一次 Quick Look 门禁评估结果
    public private(set) var lastQuickLookDecision: QuickLookPreviewDecision?

    /// 是否正在执行只读扫描
    public private(set) var isScanning: Bool = false

    /// 扫描实时进度快照
    public private(set) var scanProgress: ScanProgress?

    /// 最近一次扫描错误信息
    public private(set) var scanErrorMessage: String?

    /// 单调递增的扫描代次标识，防止已取消或过期旧任务回写状态
    public private(set) var currentScanGeneration: UInt64 = 0

    /// 关联的 Quick Look 协调器（用于切换目录/改选中/退出时自动清理预览）
    public weak var quickLookCoordinator: QuickLookCoordinator?

    private var activeScanner: ScannerActor?
    private var activeScanTask: Task<Void, Never>?

    /// 当前正在展示的目录节点
    public var currentRootNode: RadarTreeNode? {
        breadcrumbStack.last ?? rootNode
    }

    /// 当前选中的节点对象
    public var selectedNode: RadarTreeNode? {
        guard let selectedNodeID else {
            return nil
        }
        return rootNode?.findNode(id: selectedNodeID)
    }

    /// 当前下钻深度（根层级为 `0`）
    public var currentDepth: Int {
        max(0, breadcrumbStack.count - 1)
    }

    /// 是否允许向上回退
    public var canNavigateUp: Bool {
        breadcrumbStack.count > 1
    }

    /// 创建空间地图状态控制器。
    /// - Parameters:
    ///   - rootNode: 可选初始目录树根节点。
    ///   - quickLookCoordinator: 可选关联的 Quick Look 协调器。
    public init(rootNode: RadarTreeNode? = nil, quickLookCoordinator: QuickLookCoordinator? = nil) {
        self.rootNode = rootNode
        self.quickLookCoordinator = quickLookCoordinator
        if let rootNode {
            self.breadcrumbStack = [rootNode]
            self.selectedNodeID = rootNode.children.first?.id ?? rootNode.id
        } else {
            self.breadcrumbStack = []
            self.selectedNodeID = nil
        }
    }

    /// 加载或替换空间地图目录树、推进扫描代次并清理已有预览状态。
    public func loadTree(_ root: RadarTreeNode?) {
        currentScanGeneration &+= 1
        activeScanTask?.cancel()
        activeScanTask = nil
        activeScanner = nil
        isScanning = false
        scanProgress = nil
        applyLoadedTree(root)
    }

    /// 从 `#3 ScanResult` 自动组装层级目录树并同步覆盖范围摘要。
    public func loadScanResult(_ result: ScanResult) {
        currentScanGeneration &+= 1
        activeScanTask?.cancel()
        activeScanTask = nil
        activeScanner = nil
        isScanning = false
        scanProgress = nil
        coverageSummary = RadarScanCoverageSummary(scanResult: result)
        scanErrorMessage = nil
        applyLoadedTree(RadarTreeNode.buildTree(from: result))
    }

    private func applyLoadedTree(_ root: RadarTreeNode?) {
        quickLookCoordinator?.clearPreview()
        rootNode = root
        lastQuickLookDecision = nil
        if let root {
            breadcrumbStack = [root]
            selectedNodeID = root.children.first?.id ?? root.id
        } else {
            breadcrumbStack = []
            selectedNodeID = nil
        }
    }

    /// 对用户明确选定的目录发起 `#3 ScannerActor` 只读扫描并展示结果（绝不自动扫描敏感目录）。
    public func scanDirectory(at url: URL, scanner: ScannerActor = ScannerActor()) async {
        activeScanTask?.cancel()
        if let previousScanner = activeScanner {
            Task { await previousScanner.cancel() }
        }

        currentScanGeneration &+= 1
        let generation = currentScanGeneration
        quickLookCoordinator?.clearPreview()
        activeScanner = scanner
        isScanning = true
        scanProgress = nil
        scanErrorMessage = nil

        let task = Task { @MainActor in
            do {
                let result = try await scanner.scan(rootURL: url) { [weak self] progress in
                    await MainActor.run {
                        guard let self, self.currentScanGeneration == generation else { return }
                        self.scanProgress = progress
                    }
                }
                guard self.currentScanGeneration == generation else { return }
                self.coverageSummary = RadarScanCoverageSummary(scanResult: result)
                self.scanErrorMessage = nil
                self.applyLoadedTree(RadarTreeNode.buildTree(from: result))
            } catch {
                guard self.currentScanGeneration == generation else { return }
                self.scanErrorMessage = error.localizedDescription
            }
            guard self.currentScanGeneration == generation else { return }
            self.isScanning = false
            self.activeScanner = nil
            self.activeScanTask = nil
        }
        activeScanTask = task
        await task.value
    }

    /// 取消当前正在进行的只读扫描并立即推进代次，确保旧任务绝不再回写任何状态。
    public func cancelScan() {
        currentScanGeneration &+= 1
        let scanner = activeScanner
        activeScanTask?.cancel()
        activeScanTask = nil
        activeScanner = nil
        isScanning = false
        scanProgress = nil
        Task {
            await scanner?.cancel()
        }
    }

    /// 选中指定节点（同步 Treemap、`NSOutlineView`、右侧检视器，并清理前序预览）。
    public func selectNode(id: String?) {
        if selectedNodeID != id {
            quickLookCoordinator?.clearPreview()
        }
        selectedNodeID = id
        lastQuickLookDecision = nil
    }

    /// 下钻进入指定目录节点并更新面包屑路径。
    public func drillDown(to nodeID: String) {
        guard let rootNode,
              let target = rootNode.findNode(id: nodeID),
              target.isDirectory,
              let path = rootNode.breadcrumbPath(to: nodeID) else {
            return
        }
        quickLookCoordinator?.clearPreview()
        breadcrumbStack = path
        selectedNodeID = target.children.first?.id ?? target.id
        lastQuickLookDecision = nil
    }

    /// 点击面包屑回退到指定上级目录节点。
    public func navigateToBreadcrumb(nodeID: String) {
        guard let index = breadcrumbStack.firstIndex(where: { $0.id == nodeID }) else {
            return
        }
        quickLookCoordinator?.clearPreview()
        breadcrumbStack = Array(breadcrumbStack.prefix(index + 1))
        if let current = breadcrumbStack.last {
            selectedNodeID = current.children.first?.id ?? current.id
        }
        lastQuickLookDecision = nil
    }

    /// 返回上一级目录。
    public func navigateUp() {
        guard breadcrumbStack.count > 1 else {
            return
        }
        quickLookCoordinator?.clearPreview()
        breadcrumbStack.removeLast()
        if let current = breadcrumbStack.last {
            selectedNodeID = current.children.first?.id ?? current.id
        }
        lastQuickLookDecision = nil
    }

    /// 计算当前目录在指定画布范围内的 Treemap 矩形布局。
    public func treemapItems(in bounds: CGRect) -> [TreemapRectItem] {
        guard let currentRootNode else {
            return []
        }
        return TreemapLayoutEngine.layout(
            nodes: currentRootNode.children,
            in: bounds,
            depth: currentDepth
        )
    }

    /// 评估当前选中节点的 Quick Look 静态门禁（不打开系统面板，便于单测验证）。
    @discardableResult
    public func evaluateQuickLookForSelected() -> QuickLookPreviewDecision? {
        guard let node = selectedNode else {
            lastQuickLookDecision = nil
            return nil
        }
        let decision = QuickLookPreviewPolicy.evaluate(node)
        lastQuickLookDecision = decision
        return decision
    }

    /// 通过 `QuickLookCoordinator` 对选中节点执行受实时复核门禁保护的 Quick Look 校验/预览。
    public func triggerQuickLookForSelected(using coordinator: QuickLookCoordinator) {
        quickLookCoordinator = coordinator
        guard let node = selectedNode else {
            lastQuickLookDecision = nil
            return
        }
        lastQuickLookDecision = coordinator.previewIfAllowed(node)
    }
}

/// 全盘空间地图主视图：组合扫描入口、覆盖范围提示、面包屑、`Canvas` Treemap、`NSOutlineView` 四时间列与右侧证据检视器。
public struct SpaceRadarMapView: View {
    @State private var ownedViewModel: RadarViewModel
    private let externalViewModel: RadarViewModel?
    private let localization: LocalizationController?
    private let mode: RadarMapPresentation
    @State private var quickLookCoordinator: QuickLookCoordinator?

    private var viewModel: RadarViewModel {
        externalViewModel ?? ownedViewModel
    }

    private var isEnglish: Bool {
        RadarLocalization.isEnglish(localization)
    }

    /// 创建全盘空间地图主视图（支持注入外部 ViewModel）。
    public init(viewModel: RadarViewModel) {
        self.init(viewModel: viewModel, localization: nil, mode: .scan)
    }

    init(
        viewModel: RadarViewModel? = nil,
        localization: LocalizationController? = nil,
        mode: RadarMapPresentation = .scan
    ) {
        self.externalViewModel = viewModel
        self._ownedViewModel = State(initialValue: viewModel ?? RadarViewModel())
        self.localization = localization
        self.mode = mode
        self._quickLookCoordinator = State(initialValue: mode.allowsFileActions ? QuickLookCoordinator() : nil)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if mode.allowsFileActions { scanHeaderBar }
            Divider()

            TreemapBreadcrumbBar(
                breadcrumbs: viewModel.breadcrumbStack,
                canNavigateUp: viewModel.canNavigateUp,
                isEnglish: isEnglish,
                onSelectBreadcrumb: { viewModel.navigateToBreadcrumb(nodeID: $0.id) },
                onNavigateUp: { viewModel.navigateUp() }
            )
            Divider()

            if let currentRoot = viewModel.currentRootNode {
                if mode == .example {
                    GeometryReader { geometry in
                        if mode.showsSideInspector(at: geometry.size.width) {
                            splitMap(currentRoot)
                        } else {
                            VStack(spacing: 0) {
                                mapAndOutline(currentRoot)
                                Divider()
                                compactSelection
                            }
                        }
                    }
                } else {
                    splitMap(currentRoot)
                }
            } else {
                emptyContent
            }
        }
        .onAppear {
            if let quickLookCoordinator {
                viewModel.quickLookCoordinator = quickLookCoordinator
            }
        }
        .onDisappear {
            quickLookCoordinator?.clearPreview()
        }
    }

    private func splitMap(_ root: RadarTreeNode) -> some View {
        HSplitView {
            mapAndOutline(root)
                .frame(minWidth: mode == .example ? 440 : 480)
            RadarEvidenceInspectorView(
                selectedNode: viewModel.selectedNode,
                quickLookDecision: viewModel.lastQuickLookDecision,
                isEnglish: isEnglish,
                onTriggerQuickLook: requestQuickLook,
                onDrillDown: { viewModel.drillDown(to: $0) },
                showsFileEvidence: mode.allowsFileActions
            )
            .frame(minWidth: mode == .example ? 260 : 270, idealWidth: 300, maxWidth: 360)
        }
    }

    private func mapAndOutline(_ root: RadarTreeNode) -> some View {
        VSplitView {
            TreemapCanvasView(
                nodes: root.children,
                selectedNodeID: viewModel.selectedNodeID,
                depth: viewModel.currentDepth,
                onSelectNode: { viewModel.selectNode(id: $0) },
                onDrillDown: { viewModel.drillDown(to: $0) }
            )
            .frame(minHeight: mode == .example ? 190 : 220)

            RadarOutlineViewRepresentable(
                rootNode: root,
                selectedNodeID: viewModel.selectedNodeID,
                isEnglish: isEnglish,
                onSelectNode: { viewModel.selectNode(id: $0) },
                onDrillDown: { viewModel.drillDown(to: $0) },
                onRequestQuickLook: requestQuickLook,
                allowsQuickLook: mode.allowsFileActions
            )
            .frame(minHeight: mode == .example ? 150 : 200)
        }
    }

    private var compactSelection: some View {
        let selected = viewModel.selectedNode?.name ?? (isEnglish ? "None" : "无")
        let caption = isEnglish ? "Selected: " : "已选择："
        return Text(caption + selected)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }

    private var emptyContent: some View {
        let title = if mode == .example {
            isEnglish ? "No Example Items" : "没有示例条目"
        } else {
            isEnglish ? "No Scan Loaded" : "尚未加载空间扫描结果"
        }
        let description = if mode == .example {
            isEnglish ? "No disk was scanned." : "没有执行磁盘扫描。"
        } else {
            isEnglish
                ? "Choose a directory to run a read-only scan and inspect the Treemap, 4-timestamp outline tree, and Quick Look safety gate."
                : "请点击上方“选择目录只读扫描”发起扫描，将在此展示交互式空间 Treemap、四时间目录树与安全证据检视器。"
        }
        return ContentUnavailableView(title, systemImage: "square.grid.3x3.topleft.filled", description: Text(description))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func requestQuickLook() {
        guard mode.allowsFileActions, let quickLookCoordinator else { return }
        viewModel.triggerQuickLookForSelected(using: quickLookCoordinator)
    }

    private var scanHeaderBar: some View {
        HStack(spacing: 10) {
            if viewModel.isScanning {
                ProgressView()
                    .controlSize(.small)
                Text(scanProgressText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button(isEnglish ? "Cancel Scan" : "取消扫描") {
                    viewModel.cancelScan()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button {
                    pickDirectoryAndScan()
                } label: {
                    Label(isEnglish ? "Choose Directory & Scan" : "选择目录只读扫描", systemImage: "folder.badge.magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if let summary = viewModel.coverageSummary {
                Label(
                    summary.bannerText(isEnglish: isEnglish),
                    systemImage: summary.isComplete ? "checkmark.shield" : "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(summary.isComplete ? Color.secondary : Color.orange)
                .lineLimit(1)
            } else if let error = viewModel.scanErrorMessage {
                Label(error, systemImage: "xmark.octagon")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.background)
    }

    private var scanProgressText: String {
        guard let progress = viewModel.scanProgress else {
            return isEnglish ? "Scanning (read-only)…" : "正在只读扫描…"
        }
        return isEnglish
            ? "Scanned \(progress.scannedCount) items · \(RadarFormatting.formatBytes(progress.uniquePhysicalBytes))"
            : "已扫描 \(progress.scannedCount) 项 · \(RadarFormatting.formatBytes(progress.uniquePhysicalBytes))"
    }

    private func pickDirectoryAndScan() {
        guard mode.allowsFileActions else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = isEnglish ? "Scan (Read-Only)" : "只读扫描"
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        Task {
            await viewModel.scanDirectory(at: url)
        }
    }
}
