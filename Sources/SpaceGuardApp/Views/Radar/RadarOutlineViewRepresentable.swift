import AppKit
import SwiftUI

/// `NSOutlineView` 惰性虚拟化行包装对象。
///
/// 初始化时绝不递归整棵目录树，仅在 `NSOutlineView` 真正展开某节点并请求子项时
/// 才按需创建该层直接子节点，并对单目录超大子节点数量施加有界门禁。
public final class RadarOutlineRowItem: NSObject {
    /// 单目录直接子节点渲染上限（防止极端百万级目录一次性分配过多行对象）
    public static let maxDirectChildrenPerNode = 10_000

    /// 绑定的只读树节点
    public let node: RadarTreeNode

    /// 已按需创建的直接子节点缓存；未展开前保持为 `nil`
    private var cachedChildren: [RadarOutlineRowItem]?

    /// 当前节点是否已触发直接子节点实例化
    public var hasMaterializedChildren: Bool {
        cachedChildren != nil
    }

    /// 直接子节点数量（受 `maxDirectChildrenPerNode` 上限保护，不触发子节点实例化）
    public var childCount: Int {
        min(node.children.count, Self.maxDirectChildrenPerNode)
    }

    /// 创建单个节点的惰性行包装对象（时间与空间复杂度均为 O(1)）。
    public init(node: RadarTreeNode) {
        self.node = node
        self.cachedChildren = nil
        super.init()
    }

    /// 按需获取指定索引的直接子节点（首次访问时仅实例化当前层直接子节点，绝不递归后代）。
    public func child(at index: Int) -> RadarOutlineRowItem {
        let materialized = materializeDirectChildrenIfNeeded()
        return materialized[index]
    }

    /// 统计当前节点及其已惰性展开子树中已实际创建的行对象总数（用于单测验证惰性门禁）。
    public func countMaterializedItems() -> Int {
        guard let cachedChildren else {
            return 1
        }
        return 1 + cachedChildren.reduce(0) { $0 + $1.countMaterializedItems() }
    }

    /// 仅在已惰性展开的行对象中查找目标节点（绝不为了选中同步而强制展开未访问子树）。
    func findMaterializedRow(nodeID: String) -> RadarOutlineRowItem? {
        if node.id == nodeID {
            return self
        }
        guard let cachedChildren else {
            return nil
        }
        for child in cachedChildren {
            if let matched = child.findMaterializedRow(nodeID: nodeID) {
                return matched
            }
        }
        return nil
    }

    private func materializeDirectChildrenIfNeeded() -> [RadarOutlineRowItem] {
        if let cachedChildren {
            return cachedChildren
        }
        let limit = min(node.children.count, Self.maxDirectChildrenPerNode)
        let items = node.children.prefix(limit).map { RadarOutlineRowItem(node: $0) }
        cachedChildren = items
        return items
    }
}

/// 支持空格键触发 Quick Look 门禁检查的自定义 `NSOutlineView`。
final class RadarSpaceOutlineView: NSOutlineView {
    var onSpaceKeyPressed: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        // 空格键 keyCode == 49
        if event.keyCode == 49 {
            onSpaceKeyPressed?()
            return
        }
        super.keyDown(with: event)
    }
}

/// 桥接 AppKit `NSOutlineView` 的虚拟化目录树视图（四时间分列 + 双口径大小列）。
public struct RadarOutlineViewRepresentable: NSViewRepresentable {
    /// 当前目录树根节点
    public let rootNode: RadarTreeNode?

    /// 当前选中的节点 ID
    public let selectedNodeID: String?

    /// 是否使用英文界面标题
    public let isEnglish: Bool

    /// 选中节点回调
    public let onSelectNode: (String?) -> Void

    /// 双击目录节点下钻回调
    public let onDrillDown: (String) -> Void

    /// 按下空格键请求 Quick Look 门禁预览的回调
    public let onRequestQuickLook: () -> Void

    private enum ColumnID: String, CaseIterable {
        case name = "radar.col.name"
        case allocated = "radar.col.allocated"
        case logical = "radar.col.logical"
        case createdAt = "radar.col.created"
        case modifiedAt = "radar.col.modified"
        case accessedAt = "radar.col.accessed"
        case firstSeenAt = "radar.col.firstSeen"

        func title(isEnglish: Bool) -> String {
            switch self {
            case .name: return isEnglish ? "Name" : "名称"
            case .allocated: return isEnglish ? "Allocated" : "物理占用"
            case .logical: return isEnglish ? "Logical" : "逻辑大小"
            case .createdAt: return isEnglish ? "Created" : "创建时间"
            case .modifiedAt: return isEnglish ? "Modified" : "修改时间"
            case .accessedAt: return isEnglish ? "Accessed" : "访问时间"
            case .firstSeenAt: return isEnglish ? "First Seen" : "首见时间"
            }
        }

        var defaultWidth: CGFloat {
            switch self {
            case .name: return 220
            case .allocated, .logical: return 96
            case .createdAt, .modifiedAt, .accessedAt, .firstSeenAt: return 155
            }
        }
    }

    /// 创建 AppKit 目录树桥接视图。
    public init(
        rootNode: RadarTreeNode?,
        selectedNodeID: String?,
        isEnglish: Bool = false,
        onSelectNode: @escaping (String?) -> Void,
        onDrillDown: @escaping (String) -> Void,
        onRequestQuickLook: @escaping () -> Void
    ) {
        self.rootNode = rootNode
        self.selectedNodeID = selectedNodeID
        self.isEnglish = isEnglish
        self.onSelectNode = onSelectNode
        self.onDrillDown = onDrillDown
        self.onRequestQuickLook = onRequestQuickLook
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let outlineView = RadarSpaceOutlineView()
        outlineView.style = .inset
        outlineView.usesAlternatingRowBackgroundColors = true
        outlineView.allowsMultipleSelection = false
        outlineView.allowsColumnResizing = true
        outlineView.allowsColumnReordering = false
        outlineView.rowHeight = 22
        outlineView.columnAutoresizingStyle = .noColumnAutoresizing

        for columnDef in ColumnID.allCases {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(columnDef.rawValue))
            column.title = columnDef.title(isEnglish: isEnglish)
            column.width = columnDef.defaultWidth
            column.minWidth = 72
            outlineView.addTableColumn(column)
            if columnDef == .name {
                outlineView.outlineTableColumn = column
            }
        }

        outlineView.dataSource = context.coordinator
        outlineView.delegate = context.coordinator
        outlineView.target = context.coordinator
        outlineView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        outlineView.onSpaceKeyPressed = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onRequestQuickLook()
        }

        scrollView.documentView = outlineView
        context.coordinator.outlineView = outlineView
        context.coordinator.updateRoot(rootNode, selectedNodeID: selectedNodeID, isEnglish: isEnglish)
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.updateRoot(rootNode, selectedNodeID: selectedNodeID, isEnglish: isEnglish)
    }

    @MainActor
    public final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var parent: RadarOutlineViewRepresentable
        weak var outlineView: RadarSpaceOutlineView?
        private var currentRootItem: RadarOutlineRowItem?
        private var lastRootNodeID: String?
        private var lastIsEnglish: Bool?
        private var isSyncingSelection = false

        init(parent: RadarOutlineViewRepresentable) {
            self.parent = parent
            super.init()
        }

        func updateRoot(_ rootNode: RadarTreeNode?, selectedNodeID: String?, isEnglish: Bool) {
            if lastIsEnglish != isEnglish {
                lastIsEnglish = isEnglish
                updateColumnTitles(isEnglish: isEnglish)
            }

            if rootNode?.id != lastRootNodeID || currentRootItem?.node != rootNode {
                lastRootNodeID = rootNode?.id
                currentRootItem = rootNode.map { RadarOutlineRowItem(node: $0) }
                outlineView?.reloadData()
            }
            syncSelection(selectedNodeID: selectedNodeID)
        }

        private func updateColumnTitles(isEnglish: Bool) {
            guard let outlineView else { return }
            for column in outlineView.tableColumns {
                if let colDef = ColumnID(rawValue: column.identifier.rawValue) {
                    column.title = colDef.title(isEnglish: isEnglish)
                }
            }
        }

        private func syncSelection(selectedNodeID: String?) {
            guard let outlineView else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false }

            guard let targetID = selectedNodeID,
                  let targetItem = currentRootItem?.findMaterializedRow(nodeID: targetID) else {
                outlineView.deselectAll(nil)
                return
            }

            let rowIndex = outlineView.row(forItem: targetItem)
            if rowIndex >= 0, outlineView.selectedRow != rowIndex {
                outlineView.selectRowIndexes(IndexSet(integer: rowIndex), byExtendingSelection: false)
                outlineView.scrollRowToVisible(rowIndex)
            }
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let clickedRow = outlineView.clickedRow
            guard clickedRow >= 0,
                  let rowItem = outlineView.item(atRow: clickedRow) as? RadarOutlineRowItem else {
                return
            }
            if rowItem.node.isDirectory {
                parent.onDrillDown(rowItem.node.id)
            }
        }

        // MARK: - NSOutlineViewDataSource

        public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if item == nil {
                return currentRootItem?.childCount ?? 0
            }
            guard let rowItem = item as? RadarOutlineRowItem else {
                return 0
            }
            return rowItem.childCount
        }

        public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if item == nil, let root = currentRootItem {
                return root.child(at: index)
            }
            if let rowItem = item as? RadarOutlineRowItem {
                return rowItem.child(at: index)
            }
            return NSObject()
        }

        public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let rowItem = item as? RadarOutlineRowItem else {
                return false
            }
            return rowItem.node.isDirectory && rowItem.childCount > 0
        }

        // MARK: - NSOutlineViewDelegate

        public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let rowItem = item as? RadarOutlineRowItem,
                  let columnIdentifier = tableColumn?.identifier,
                  let column = ColumnID(rawValue: columnIdentifier.rawValue) else {
                return nil
            }

            let cellID = NSUserInterfaceItemIdentifier("cell.\(column.rawValue)")
            let cellView: NSTableCellView
            if let reused = outlineView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView {
                cellView = reused
            } else {
                cellView = makeCellView(identifier: cellID, alignment: column == .allocated || column == .logical ? .right : .left)
            }

            cellView.textField?.stringValue = cellText(for: rowItem.node, column: column)
            if column == .name {
                let symbolName = rowItem.node.isDirectory ? "folder.fill" : "doc.fill"
                cellView.imageView?.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            }
            return cellView
        }

        public func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outlineView else { return }
            let selectedRow = outlineView.selectedRow
            if selectedRow >= 0, let rowItem = outlineView.item(atRow: selectedRow) as? RadarOutlineRowItem {
                parent.onSelectNode(rowItem.node.id)
            } else {
                parent.onSelectNode(nil)
            }
        }

        private func makeCellView(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier

            let textField = NSTextField(labelWithString: "")
            textField.lineBreakMode = .byTruncatingMiddle
            textField.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            textField.alignment = alignment
            textField.translatesAutoresizingMaskIntoConstraints = false

            cell.addSubview(textField)
            cell.textField = textField

            if identifier.rawValue.hasSuffix(ColumnID.name.rawValue) {
                let imageView = NSImageView()
                imageView.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(imageView)
                cell.imageView = imageView

                NSLayoutConstraint.activate([
                    imageView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    imageView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    imageView.widthAnchor.constraint(equalToConstant: 14),
                    imageView.heightAnchor.constraint(equalToConstant: 14),
                    textField.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 6),
                    textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            } else {
                NSLayoutConstraint.activate([
                    textField.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }

            return cell
        }

        private func cellText(for node: RadarTreeNode, column: ColumnID) -> String {
            switch column {
            case .name:
                return node.name
            case .allocated:
                return RadarFormatting.formatBytes(node.size.allocatedBytes)
            case .logical:
                return RadarFormatting.formatBytes(node.size.logicalBytes)
            case .createdAt:
                return RadarFormatting.formatTimestamp(node.timestamps.createdAt)
            case .modifiedAt:
                return RadarFormatting.formatTimestamp(node.timestamps.modifiedAt)
            case .accessedAt:
                return RadarFormatting.formatTimestamp(node.timestamps.accessedAt)
            case .firstSeenAt:
                return RadarFormatting.formatTimestamp(node.timestamps.firstSeenAt)
            }
        }
    }
}
