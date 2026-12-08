import Observation
import SwiftUI

/// 全盘空间地图状态控制器（支持注入合成目录树状态、选中、下钻、面包屑回退与 Quick Look 门禁评估）。
@MainActor
@Observable
public final class RadarViewModel {
    /// 注入的完整只读目录树根节点
    public private(set) var rootNode: RadarTreeNode?

    /// 当前下钻面包屑栈（首元素为根，末元素为当前展示目录）
    public private(set) var breadcrumbStack: [RadarTreeNode]

    /// 当前选中的节点 ID
    public var selectedNodeID: String?

    /// 最近一次 Quick Look 门禁评估结果
    public private(set) var lastQuickLookDecision: QuickLookPreviewDecision?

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
    /// - Parameter rootNode: 可选初始目录树根节点。
    public init(rootNode: RadarTreeNode? = nil) {
        self.rootNode = rootNode
        if let rootNode {
            self.breadcrumbStack = [rootNode]
            self.selectedNodeID = rootNode.children.first?.id ?? rootNode.id
        } else {
            self.breadcrumbStack = []
            self.selectedNodeID = nil
        }
    }

    /// 加载或替换空间地图目录树并重置面包屑到根节点。
    /// - Parameter root: 新的目录树根节点（传 `nil` 清空为空态）。
    public func loadTree(_ root: RadarTreeNode?) {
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

    /// 选中指定节点（同步 Treemap、`NSOutlineView` 与右侧检视器）。
    /// - Parameter id: 目标节点 ID；传 `nil` 清空选中。
    public func selectNode(id: String?) {
        selectedNodeID = id
        lastQuickLookDecision = nil
    }

    /// 下钻进入指定目录节点并更新面包屑路径。
    /// - Parameter nodeID: 目标目录节点 ID。
    public func drillDown(to nodeID: String) {
        guard let rootNode,
              let target = rootNode.findNode(id: nodeID),
              target.isDirectory,
              let path = rootNode.breadcrumbPath(to: nodeID) else {
            return
        }
        breadcrumbStack = path
        selectedNodeID = target.children.first?.id ?? target.id
        lastQuickLookDecision = nil
    }

    /// 点击面包屑回退到指定上级目录节点。
    /// - Parameter nodeID: 面包屑中的目标节点 ID。
    public func navigateToBreadcrumb(nodeID: String) {
        guard let index = breadcrumbStack.firstIndex(where: { $0.id == nodeID }) else {
            return
        }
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
        breadcrumbStack.removeLast()
        if let current = breadcrumbStack.last {
            selectedNodeID = current.children.first?.id ?? current.id
        }
        lastQuickLookDecision = nil
    }

    /// 计算当前目录在指定画布范围内的 Treemap 矩形布局。
    /// - Parameter bounds: 画布矩形。
    /// - Returns: 布局结果列表。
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

    /// 评估当前选中节点的 Quick Look 安全门禁（不打开系统面板，便于单测验证）。
    /// - Returns: 门禁裁决结果；未选中节点时返回 `nil`。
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

    /// 通过 `QuickLookCoordinator` 对选中节点执行受门禁保护的 Quick Look 预览。
    /// - Parameter coordinator: `QLPreviewPanel` 协调器。
    public func triggerQuickLookForSelected(using coordinator: QuickLookCoordinator) {
        guard let node = selectedNode else {
            lastQuickLookDecision = nil
            return
        }
        lastQuickLookDecision = coordinator.previewIfAllowed(node)
    }
}

/// 全盘空间地图主视图：组合面包屑、`Canvas` Treemap、`NSOutlineView` 四时间列与右侧证据检视器。
public struct SpaceRadarMapView: View {
    @Bindable var viewModel: RadarViewModel
    @State private var quickLookCoordinator = QuickLookCoordinator()

    /// 创建全盘空间地图主视图。
    /// - Parameter viewModel: 空间地图状态控制器。
    public init(viewModel: RadarViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            TreemapBreadcrumbBar(
                breadcrumbs: viewModel.breadcrumbStack,
                canNavigateUp: viewModel.canNavigateUp,
                onSelectBreadcrumb: { viewModel.navigateToBreadcrumb(nodeID: $0.id) },
                onNavigateUp: { viewModel.navigateUp() }
            )
            Divider()

            if let currentRoot = viewModel.currentRootNode {
                HSplitView {
                    VSplitView {
                        TreemapCanvasView(
                            nodes: currentRoot.children,
                            selectedNodeID: viewModel.selectedNodeID,
                            depth: viewModel.currentDepth,
                            onSelectNode: { viewModel.selectNode(id: $0) },
                            onDrillDown: { viewModel.drillDown(to: $0) }
                        )
                        .frame(minHeight: 220)

                        RadarOutlineViewRepresentable(
                            rootNode: currentRoot,
                            selectedNodeID: viewModel.selectedNodeID,
                            onSelectNode: { viewModel.selectNode(id: $0) },
                            onDrillDown: { viewModel.drillDown(to: $0) },
                            onRequestQuickLook: {
                                viewModel.triggerQuickLookForSelected(using: quickLookCoordinator)
                            }
                        )
                        .frame(minHeight: 200)
                    }
                    .frame(minWidth: 480)

                    RadarEvidenceInspectorView(
                        selectedNode: viewModel.selectedNode,
                        quickLookDecision: viewModel.lastQuickLookDecision,
                        onTriggerQuickLook: {
                            viewModel.triggerQuickLookForSelected(using: quickLookCoordinator)
                        },
                        onDrillDown: { viewModel.drillDown(to: $0) }
                    )
                    .frame(minWidth: 270, idealWidth: 300, maxWidth: 360)
                }
            } else {
                ContentUnavailableView(
                    "尚未加载空间扫描结果",
                    systemImage: "square.grid.3x3.topleft.filled",
                    description: Text("完成只读磁盘扫描后，将在此展示交互式空间 Treemap、四时间目录树与安全证据检视器。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
