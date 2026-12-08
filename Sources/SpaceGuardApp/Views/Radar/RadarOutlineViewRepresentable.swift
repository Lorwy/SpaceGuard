import AppKit
import SwiftUI

/// `NSOutlineView` 虚拟化行包装对象（提供稳定引用身份以支持大目录树高效展开与复用）。
final class RadarOutlineRowItem: NSObject {
    let node: RadarTreeNode
    let children: [RadarOutlineRowItem]

    init(node: RadarTreeNode) {
        self.node = node
        self.children = node.children.map { RadarOutlineRowItem(node: $0) }
        super.init()
    }

    /// 递归查找指定节点 ID 对应的行包装对象。
    func findRow(nodeID: String) -> RadarOutlineRowItem? {
        if node.id == nodeID {
            return self
        }
        for child in children {
            if let matched = child.findRow(nodeID: nodeID) {
                return matched
            }
        }
        return nil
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

        var title: String {
            switch self {
            case .name: return "名称"
            case .allocated: return "物理占用"
            case .logical: return "逻辑大小"
            case .createdAt: return "创建时间"
            case .modifiedAt: return "修改时间"
            case .accessedAt: return "访问时间"
            case .firstSeenAt: return "首见时间"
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
        onSelectNode: @escaping (String?) -> Void,
        onDrillDown: @escaping (String) -> Void,
        onRequestQuickLook: @escaping () -> Void
    ) {
        self.rootNode = rootNode
        self.selectedNodeID = selectedNodeID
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
            column.title = columnDef.title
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
        context.coordinator.updateRoot(rootNode, selectedNodeID: selectedNodeID)
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.updateRoot(rootNode, selectedNodeID: selectedNodeID)
    }

    @MainActor
    public final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var parent: RadarOutlineViewRepresentable
        weak var outlineView: RadarSpaceOutlineView?
        private var currentRootItem: RadarOutlineRowItem?
        private var lastRootNodeID: String?
        private var isSyncingSelection = false

        init(parent: RadarOutlineViewRepresentable) {
            self.parent = parent
            super.init()
        }

        func updateRoot(_ rootNode: RadarTreeNode?, selectedNodeID: String?) {
            if rootNode?.id != lastRootNodeID || currentRootItem?.node != rootNode {
                lastRootNodeID = rootNode?.id
                currentRootItem = rootNode.map { RadarOutlineRowItem(node: $0) }
                outlineView?.reloadData()
                if let rootItem = currentRootItem {
                    outlineView?.expandItem(rootItem)
                }
            }
            syncSelection(selectedNodeID: selectedNodeID)
        }

        private func syncSelection(selectedNodeID: String?) {
            guard let outlineView else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false }

            guard let targetID = selectedNodeID,
                  let targetItem = currentRootItem?.findRow(nodeID: targetID) else {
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
                return currentRootItem?.children.count ?? 0
            }
            guard let rowItem = item as? RadarOutlineRowItem else {
                return 0
            }
            return rowItem.children.count
        }

        public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if item == nil, let root = currentRootItem {
                return root.children[index]
            }
            if let rowItem = item as? RadarOutlineRowItem {
                return rowItem.children[index]
            }
            return NSObject()
        }

        public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let rowItem = item as? RadarOutlineRowItem else {
                return false
            }
            return rowItem.node.isDirectory && !rowItem.children.isEmpty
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
