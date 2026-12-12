import AppKit
import Observation
import SpaceGuardCore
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
    public private(set) var currentScanGeneration: UInt64 = 0 {
        didSet { localFilter.close() }
    }

    let localFilter = SelectedMapLocalFilter()
    private var selectedMapGeneration: UInt64?

    var filterScope: SelectedMapLocalFilter.Scope? {
        guard selectedMapGeneration == currentScanGeneration, !isScanning,
              let summary = coverageSummary, summary.status == .completed,
              let selectedDirectoryPath, selectedDirectoryPath.utf8.elementsEqual(summary.rootPath.utf8),
              let root = currentRootNode, root.isDirectory, root.observedInCurrentScanAt != nil else { return nil }
        return .init(generation: currentScanGeneration, path: Data(root.path.utf8), identity: root.identity,
                     partial: !summary.isComplete)
    }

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
                let result = try await scanner.scan(rootURL: url) { [weak self = self] progress in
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

    // MARK: - 正式选定目录（与既有夹具入口相互隔离）

    typealias DirectoryRun = @Sendable (@escaping ScannerActor.ProgressHandler) async throws -> ScanResult

    enum SelectedDirectoryNotice: Equatable {
        case cancelled, permissionDenied, unavailable
    }

    private struct SelectedWork: Sendable {
        let generation: UInt64
        let path: String
        let run: DirectoryRun
    }

    private enum SelectedOutcome: Sendable {
        case map(RadarScanCoverageSummary, RadarTreeNode)
        case cancelled, permissionDenied, unavailable
    }

    private(set) var selectedDirectoryPath: String?
    private(set) var selectedDirectoryNotice: SelectedDirectoryNotice?
    @ObservationIgnored private var selectedDirectoryQueue: SelectedWork?
    @ObservationIgnored private var selectedDirectoryPump: Task<Void, Never>?
    @ObservationIgnored private var selectedDirectoryWorker: Task<SelectedOutcome, Never>?

    /// 仅由目录选择器确认后调用。nil 表示取消选择，保留现有地图和运行状态。
    @discardableResult
    func acceptSelectedDirectory(
        _ url: URL?,
        makeRun: (URL) throws -> DirectoryRun = RadarViewModel.makeSelectedDirectoryRun
    ) -> Task<Void, Never>? {
        guard let url else { return nil }
        currentScanGeneration &+= 1
        let generation = currentScanGeneration
        selectedDirectoryWorker?.cancel()
        selectedDirectoryQueue = nil
        selectedDirectoryPath = url.path
        selectedDirectoryNotice = nil
        coverageSummary = nil
        scanProgress = nil
        scanErrorMessage = nil
        applyLoadedTree(nil)

        do {
            let run = try makeRun(url)
            selectedDirectoryQueue = SelectedWork(generation: generation, path: url.path, run: run)
            isScanning = true
            if selectedDirectoryPump == nil {
                selectedDirectoryPump = Task { [weak self] in
                    await self?.drainSelectedDirectoryQueue()
                }
            }
            return selectedDirectoryPump
        } catch SpaceGuardError.permissionDenied {
            isScanning = false
            selectedDirectoryNotice = .permissionDenied
            return nil
        } catch {
            isScanning = false
            selectedDirectoryNotice = .unavailable
            return nil
        }
    }

    /// 即刻停更；正在执行的本地 I/O 只能协作结束，不会为其创建并行替代任务。
    func cancelSelectedDirectoryScan() {
        guard isScanning else { return }
        currentScanGeneration &+= 1
        selectedDirectoryQueue = nil
        selectedDirectoryWorker?.cancel()
        isScanning = false
        scanProgress = nil
        selectedDirectoryNotice = .cancelled
    }

    private func drainSelectedDirectoryQueue() async {
        while let work = selectedDirectoryQueue {
            selectedDirectoryQueue = nil
            let progress: ScannerActor.ProgressHandler = { [weak self] value in
                await self?.receiveSelectedProgress(value, generation: work.generation)
            }
            let worker = Task.detached(priority: .userInitiated) {
                do {
                    try Task.checkCancellation()
                    let result = try await work.run(progress)
                    try Task.checkCancellation()
                    guard result.status != .cancelled else { return SelectedOutcome.cancelled }
                    if result.status == .failed, result.gaps.contains(where: {
                        $0.kind == .permissionDenied || $0.kind == .sipProtected
                    }) { return .permissionDenied }
                    guard result.status == .completed,
                          result.rootPath.utf8.elementsEqual(work.path.utf8),
                          let tree = RadarTreeNode.buildSelectedDirectoryTree(from: result) else { return .unavailable }
                    try Task.checkCancellation()
                    return .map(RadarScanCoverageSummary(scanResult: result), tree)
                } catch is CancellationError {
                    return .cancelled
                } catch SpaceGuardError.permissionDenied {
                    return .permissionDenied
                } catch {
                    return .unavailable
                }
            }
            selectedDirectoryWorker = worker
            let outcome = await worker.value
            selectedDirectoryWorker = nil
            guard currentScanGeneration == work.generation else { continue }
            isScanning = false
            scanProgress = nil
            switch outcome {
            case let .map(summary, tree):
                coverageSummary = summary
                applyLoadedTree(tree)
                selectedMapGeneration = work.generation
            case .cancelled:
                selectedDirectoryNotice = .cancelled
            case .permissionDenied:
                selectedDirectoryNotice = .permissionDenied
            case .unavailable:
                selectedDirectoryNotice = .unavailable
            }
        }
        selectedDirectoryPump = nil
    }

    private func receiveSelectedProgress(_ progress: ScanProgress, generation: UInt64) {
        guard isScanning, currentScanGeneration == generation else { return }
        scanProgress = progress
    }

    private nonisolated static func makeSelectedDirectoryRun(_ url: URL) throws -> DirectoryRun {
        // 在选择确认时获得目录能力；实际目录遍历和建图不占用主线程。
        let scanner = ScannerActor(sampler: try SelectedDirectorySampler(selectedDirectoryURL: url))
        return { progress in
            try await scanner.scan(
                rootURL: url, configuration: ScanConfiguration(followMountPoints: false, maxDepth: 64),
                storage: nil, onProgress: progress
            )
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

    /// 先完整验证当前命中，再一次进入直属目录；不逐层下钻或触发预览。
    func revealFilterHit(_ row: SelectedMapLocalFilter.Row) {
        guard let route = localFilter.destination(for: row, on: self), let file = route.last else { return }
        localFilter.close()
        quickLookCoordinator?.clearPreview()
        breadcrumbStack.append(contentsOf: route.dropLast())
        selectedNodeID = file.id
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
        localFilter.close()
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
        localFilter.close()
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
        localFilter.close()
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
    @State private var selectedDirectoryPicker: NSOpenPanel?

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
            if mode == .selectedDirectory {
                selectedDirectoryHeader
            } else if mode.allowsFileActions {
                scanHeaderBar
            }
            Divider()

            TreemapBreadcrumbBar(
                breadcrumbs: viewModel.breadcrumbStack,
                canNavigateUp: viewModel.canNavigateUp,
                isEnglish: isEnglish,
                onSelectBreadcrumb: { viewModel.navigateToBreadcrumb(nodeID: $0.id) },
                onNavigateUp: { viewModel.navigateUp() }
            )
            Divider()

            if mode == .selectedDirectory, viewModel.filterScope != nil {
                SelectedMapLocalFilterView(model: viewModel, isEnglish: isEnglish)
                Divider()
            }

            if let currentRoot = viewModel.currentRootNode {
                if mode != .scan {
                    GeometryReader { geometry in
                        if mode.showsSideInspector(at: geometry.size.width) {
                            splitMap(currentRoot)
                        } else {
                            VStack(spacing: 0) {
                                mapAndOutline(currentRoot)
                                Divider()
                                compactSelection(at: geometry.size.width, root: currentRoot)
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
            if mode == .selectedDirectory {
                viewModel.localFilter.close()
                let panel = selectedDirectoryPicker
                selectedDirectoryPicker = nil
                panel?.cancel(nil)
                viewModel.cancelSelectedDirectoryScan()
            }
        }
    }

    private func splitMap(_ root: RadarTreeNode) -> some View {
        HSplitView {
            mapAndOutline(root)
                .frame(minWidth: mode == .example ? 440 : 480)
            evidenceInspector(for: viewModel.selectedNode)
            .frame(minWidth: mode == .example ? 260 : 270, idealWidth: 300, maxWidth: 360)
        }
    }

    func evidenceInspector(for node: RadarTreeNode?) -> RadarEvidenceInspectorView {
        RadarEvidenceInspectorView(
            selectedNode: node,
            quickLookDecision: viewModel.lastQuickLookDecision,
            isEnglish: isEnglish,
            onTriggerQuickLook: requestQuickLook,
            onDrillDown: { viewModel.drillDown(to: $0) },
            showsFileEvidence: mode.allowsFileActions,
            lastTimestamp: lastTimestamp
        )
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
                allowsQuickLook: mode.allowsFileActions,
                lastTimestamp: lastTimestamp
            )
            .frame(minHeight: mode == .example ? 150 : 200)
        }
    }

    private var lastTimestamp: RadarLastTimestampPresentation {
        mode == .selectedDirectory ? .currentObservation : .firstSeen
    }

    /// 仅真实选定目录的窄版可展开只读证据；示例仍保留原有名称提示。
    func compactEvidenceSelection(at width: CGFloat) -> RadarTreeNode? {
        guard mode == .selectedDirectory, !mode.showsSideInspector(at: width), width.isFinite, width > 0,
              let root = viewModel.currentRootNode, let selection = viewModel.selectedNodeID else { return nil }
        return root.findNode(id: selection)
    }

    struct CompactEvidenceIdentity: Hashable {
        let scanGeneration: UInt64
        let currentRootID: String
        let nodeID: String
    }

    func compactEvidenceIdentity(root: RadarTreeNode, selection: RadarTreeNode) -> CompactEvidenceIdentity {
        .init(scanGeneration: viewModel.currentScanGeneration, currentRootID: root.id, nodeID: selection.id)
    }

    @ViewBuilder
    private func compactSelection(at width: CGFloat, root: RadarTreeNode) -> some View {
        if let node = compactEvidenceSelection(at: width) {
            DisclosureGroup {
                evidenceInspector(for: node)
                    .frame(height: 200)
            } label: {
                Text(isEnglish ? "Selected item details: \(node.name)" : "选中项详情：\(node.name)")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            // 禁止把先前节点或扫描代次的展开状态带入替换的根或选区。
            .id(compactEvidenceIdentity(root: root, selection: node))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        } else {
            compactSelectionCaption
        }
    }

    private var compactSelectionCaption: some View {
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

    /// 选定目录只读入口的统一展示投影（由生产渲染唯一消费，便于跨环境验证）。
    struct SelectedDirectoryEntryPresentation: Equatable {
        let actionTitle: String
        let emptyTitle: String
        let emptyDescription: String
        let statusNotice: String?
        let allowsFileActions: Bool
    }

    /// 将选定目录扫描提示映射为本地化只读文案。
    static func selectedDirectoryStatusNotice(
        for notice: RadarViewModel.SelectedDirectoryNotice?,
        isEnglish: Bool
    ) -> String? {
        switch notice {
        case .none:
            return nil
        case .cancelled:
            return isEnglish ? "Scan cancelled." : "扫描已取消。"
        case .permissionDenied:
            return isEnglish
                ? "No read access to the selected directory. Choose another directory."
                : "没有所选目录的读取权限。请选择其他目录。"
        case .unavailable:
            return isEnglish
                ? "Could not read the selected directory. Choose another local directory."
                : "无法读取所选目录。请选择其他本地目录。"
        }
    }

    /// 产出选定目录只读入口的标题、空态文案、状态提示及文件动作门控。
    var selectedDirectoryEntryPresentation: SelectedDirectoryEntryPresentation {
        SelectedDirectoryEntryPresentation(
            actionTitle: isEnglish ? "Choose Directory & Scan" : "选择目录只读扫描",
            emptyTitle: isEnglish ? "No Scan Loaded" : "尚未加载空间扫描结果",
            emptyDescription: isEnglish
                ? "Choose a local directory to view its space map. Nothing is scanned until you choose."
                : "选择一个本地目录查看空间地图。确认前不会扫描任何内容。",
            statusNotice: Self.selectedDirectoryStatusNotice(
                for: viewModel.selectedDirectoryNotice,
                isEnglish: isEnglish
            ),
            allowsFileActions: mode.allowsFileActions
        )
    }

    private var emptyContent: some View {
        let selectedPresentation = selectedDirectoryEntryPresentation
        let title = if mode == .example {
            isEnglish ? "No Example Items" : "没有示例条目"
        } else if mode == .selectedDirectory {
            selectedPresentation.emptyTitle
        } else {
            isEnglish ? "No Scan Loaded" : "尚未加载空间扫描结果"
        }
        let description = if mode == .example {
            isEnglish ? "No disk was scanned." : "没有执行磁盘扫描。"
        } else if mode == .selectedDirectory {
            selectedPresentation.emptyDescription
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

    private var selectedDirectoryHeader: some View {
        let entryPresentation = selectedDirectoryEntryPresentation
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    showSelectedDirectoryPicker()
                } label: {
                    Label(
                        entryPresentation.actionTitle,
                        systemImage: "folder.badge.magnifyingglass"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedDirectoryPicker != nil)
                .accessibilityHint(
                    isEnglish
                        ? "Opens a folder picker for a read-only map scan"
                        : "打开目录选择器以发起只读空间地图扫描"
                )

                if viewModel.isScanning {
                    ProgressView().controlSize(.small)
                    Text(scanProgressText).font(.caption).lineLimit(1)
                    Button(isEnglish ? "Cancel Scan" : "取消扫描") {
                        viewModel.cancelSelectedDirectoryScan()
                    }
                }
                Spacer(minLength: 0)
            }
            if let path = viewModel.selectedDirectoryPath {
                Text(path).font(.caption).lineLimit(1).truncationMode(.middle).help(path)
            }
            if let notice = viewModel.selectedDirectoryNotice, let text = entryPresentation.statusNotice {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(notice == .cancelled ? Color.secondary : Color.orange)
            } else if let summary = viewModel.coverageSummary {
                Text(summary.selectedDirectoryBanner(isEnglish: isEnglish))
                    .font(.caption).foregroundStyle(summary.isComplete ? Color.secondary : Color.orange)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.background)
    }

    private func showSelectedDirectoryPicker() {
        guard mode == .selectedDirectory, selectedDirectoryPicker == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = isEnglish ? "Scan (Read-Only)" : "只读扫描"
        selectedDirectoryPicker = panel
        panel.begin { response in
            guard selectedDirectoryPicker === panel else { return }
            selectedDirectoryPicker = nil
            viewModel.acceptSelectedDirectory(response == .OK ? panel.url : nil)
        }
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
