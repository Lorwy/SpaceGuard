import AppKit
import SpaceGuardCore
import SpaceGuardScanner
import SwiftUI

/// `NSOutlineView` 惰性虚拟化行包装对象。
///
/// 初始化时绝不递归整棵目录树，仅在 `NSOutlineView` 真正展开某节点并请求子项时
/// 才按需创建该层直接子节点；当单目录子项超出当前展示上限时，追加明确告知剩余项数量的提示行
/// 并支持分页继续加载，绝不静默截断。
public final class RadarOutlineRowItem: NSObject {
    /// 单目录默认每批展示的子项上限
    public static let defaultPageSize = 10_000

    /// 绑定的只读树节点
    public let node: RadarTreeNode

    /// 是否为“剩余未展示项”提示占位行
    public let isTruncationNotice: Bool

    /// 若为截断提示行，记录当前尚未展示的剩余子项数
    public let remainingHiddenCount: Int

    /// 指向所属父行包装对象（仅截断提示行持有，用于点击加载下一批）
    weak var parentRow: RadarOutlineRowItem?

    private let pageSize: Int
    private var visibleLimit: Int
    private var cachedChildren: [RadarOutlineRowItem]?

    /// 当前节点是否已触发直接子节点实例化
    public var hasMaterializedChildren: Bool {
        cachedChildren != nil
    }

    /// 当前可见的直接子节点数量（若被分页截断，末尾额外包含 1 条提示占位行）
    public var childCount: Int {
        if isTruncationNotice {
            return 0
        }
        let total = node.children.count
        if total > visibleLimit {
            return visibleLimit + 1
        }
        return total
    }

    /// 创建普通节点的惰性行包装对象（时间与空间复杂度均为 O(1)）。
    public init(node: RadarTreeNode, pageSize: Int = RadarOutlineRowItem.defaultPageSize) {
        self.node = node
        self.isTruncationNotice = false
        self.remainingHiddenCount = 0
        self.pageSize = max(1, pageSize)
        self.visibleLimit = max(1, pageSize)
        self.cachedChildren = nil
        super.init()
    }

    private init(truncationRemainingCount: Int, parentRow: RadarOutlineRowItem, pageSize: Int) {
        self.node = RadarTreeNode(
            id: "\(parentRow.node.id)::truncation::\(truncationRemainingCount)",
            identity: FileIdentity(volumeID: 0, fileID: 0),
            name: "… 还有 \(truncationRemainingCount) 项未展示（点击加载下一批）",
            path: parentRow.node.path,
            entryType: .unknown,
            size: .zero,
            timestamps: parentRow.node.timestamps,
            permissionState: .unknown,
            datalessState: .unknown,
            cloneStatus: .unknown,
            isResolvedFileURLConfirmed: false
        )
        self.isTruncationNotice = true
        self.remainingHiddenCount = truncationRemainingCount
        self.parentRow = parentRow
        self.pageSize = pageSize
        self.visibleLimit = pageSize
        self.cachedChildren = nil
        super.init()
    }

    /// 按需获取指定索引的直接子节点（首次访问时仅实例化当前可见批次，绝不递归后代）。
    public func child(at index: Int) -> RadarOutlineRowItem {
        let materialized = materializeDirectChildrenIfNeeded()
        return materialized[index]
    }

    /// 加载下一批被分页折叠的剩余子项（仅增量追加新页行，保留前页已物化子行与展开态）。
    public func loadNextPage() {
        visibleLimit += pageSize
        guard var retained = cachedChildren else {
            return
        }
        if retained.last?.isTruncationNotice == true {
            retained.removeLast()
        }
        let total = node.children.count
        let newSliceCount = min(total, visibleLimit)
        if retained.count < newSliceCount {
            let appended = node.children[retained.count..<newSliceCount].map {
                RadarOutlineRowItem(node: $0, pageSize: pageSize)
            }
            retained.append(contentsOf: appended)
        }
        if total > newSliceCount {
            retained.append(
                RadarOutlineRowItem(
                    truncationRemainingCount: total - newSliceCount,
                    parentRow: self,
                    pageSize: pageSize
                )
            )
        }
        cachedChildren = retained
    }

    /// 统计当前节点及其已惰性展开子树中已实际创建的行对象总数（用于单测验证惰性门禁）。
    public func countMaterializedItems() -> Int {
        guard let cachedChildren else {
            return 1
        }
        return 1 + cachedChildren.reduce(0) { $0 + $1.countMaterializedItems() }
    }

    /// 可先物化当前根的可见页；后代只在已展开的缓存中查找，不为选择强制展开或分页。
    func findMaterializedRow(nodeID: String, prepareRootPage: Bool = false) -> RadarOutlineRowItem? {
        if !isTruncationNotice, node.id == nodeID {
            return self
        }
        let availableChildren = prepareRootPage ? materializeDirectChildrenIfNeeded() : cachedChildren ?? []
        for child in availableChildren {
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
        let total = node.children.count
        let sliceCount = min(total, visibleLimit)
        var items = node.children.prefix(sliceCount).map {
            RadarOutlineRowItem(node: $0, pageSize: pageSize)
        }
        if total > sliceCount {
            items.append(
                RadarOutlineRowItem(
                    truncationRemainingCount: total - sliceCount,
                    parentRow: self,
                    pageSize: pageSize
                )
            )
        }
        cachedChildren = items
        return items
    }
}

/// 仅消费当前视图明确处理的快捷键，其余按键保留 AppKit 原有行为。
final class RadarSpaceOutlineView: NSOutlineView {
    var onSpaceKeyPressed: (() -> Void)?
    var onReturnKeyPressed: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, let onSpaceKeyPressed {
            onSpaceKeyPressed()
            return
        }
        // 小键盘 Enter 可附带 numericPad 标记；它不是用户修饰键。
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.numericPad)
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty, !event.isARepeat,
           onReturnKeyPressed?() == true { return }
        super.keyDown(with: event)
    }
}

/// 桥接 AppKit `NSOutlineView` 的虚拟化目录树视图（四时间分列 + 双口径大小列）。
public struct RadarOutlineViewRepresentable: NSViewRepresentable {
    public let rootNode: RadarTreeNode?
    public let selectedNodeID: String?
    public let isEnglish: Bool
    public let onSelectNode: (String?) -> Void
    public let onDrillDown: (String) -> Void
    public let onRequestQuickLook: () -> Void
    private let allowsQuickLook: Bool
    private let lastTimestamp: RadarLastTimestampPresentation

    private enum ColumnID: String, CaseIterable {
        case name = "radar.col.name"
        case allocated = "radar.col.allocated"
        case logical = "radar.col.logical"
        case createdAt = "radar.col.created"
        case modifiedAt = "radar.col.modified"
        case accessedAt = "radar.col.accessed"
        case firstSeenAt = "radar.col.firstSeen"

        func title(isEnglish: Bool, lastTimestamp: RadarLastTimestampPresentation) -> String {
            switch self {
            case .name: return isEnglish ? "Name" : "名称"
            case .allocated: return isEnglish ? "Allocated" : "物理占用"
            case .logical: return isEnglish ? "Logical" : "逻辑大小"
            case .createdAt: return isEnglish ? "Created" : "创建时间"
            case .modifiedAt: return isEnglish ? "Modified" : "修改时间"
            case .accessedAt: return isEnglish ? "Accessed" : "访问时间"
            case .firstSeenAt: return lastTimestamp.label(isEnglish: isEnglish)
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

    public init(
        rootNode: RadarTreeNode?,
        selectedNodeID: String?,
        isEnglish: Bool = false,
        onSelectNode: @escaping (String?) -> Void,
        onDrillDown: @escaping (String) -> Void,
        onRequestQuickLook: @escaping () -> Void
    ) {
        self.init(rootNode: rootNode, selectedNodeID: selectedNodeID, isEnglish: isEnglish,
                  onSelectNode: onSelectNode, onDrillDown: onDrillDown, onRequestQuickLook: onRequestQuickLook,
                  allowsQuickLook: true)
    }

    init(
        rootNode: RadarTreeNode?,
        selectedNodeID: String?,
        isEnglish: Bool,
        onSelectNode: @escaping (String?) -> Void,
        onDrillDown: @escaping (String) -> Void,
        onRequestQuickLook: @escaping () -> Void,
        allowsQuickLook: Bool,
        lastTimestamp: RadarLastTimestampPresentation = .firstSeen
    ) {
        self.rootNode = rootNode
        self.selectedNodeID = selectedNodeID
        self.isEnglish = isEnglish
        self.onSelectNode = onSelectNode
        self.onDrillDown = onDrillDown
        self.onRequestQuickLook = onRequestQuickLook
        self.allowsQuickLook = allowsQuickLook
        self.lastTimestamp = lastTimestamp
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    /// 返回目录树控件的本地化可访问性标签。
    static func outlineAccessibilityLabel(isEnglish: Bool) -> String {
        isEnglish ? "Space directory tree" : "空间目录树"
    }

    /// 统一应用目录树的可访问性标识与本地化标签。
    static func applyAccessibility(to outlineView: NSOutlineView, isEnglish: Bool) {
        outlineView.setAccessibilityLabel(outlineAccessibilityLabel(isEnglish: isEnglish))
        outlineView.setAccessibilityIdentifier("radar.outline.tree")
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
        Self.applyAccessibility(to: outlineView, isEnglish: isEnglish)

        for columnDef in ColumnID.allCases {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(columnDef.rawValue))
            column.title = columnDef.title(isEnglish: isEnglish, lastTimestamp: lastTimestamp)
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
        updateKeyboardActions(for: context.coordinator, outline: outlineView)

        scrollView.documentView = outlineView
        context.coordinator.outlineView = outlineView
        context.coordinator.updateRoot(rootNode, selectedNodeID: selectedNodeID, isEnglish: isEnglish)
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        if let outline = context.coordinator.outlineView {
            Self.applyAccessibility(to: outline, isEnglish: isEnglish)
            updateKeyboardActions(for: context.coordinator, outline: outline)
        }
        context.coordinator.updateRoot(rootNode, selectedNodeID: selectedNodeID, isEnglish: isEnglish)
    }

    private func updateKeyboardActions(for coordinator: Coordinator, outline: RadarSpaceOutlineView) {
        if allowsQuickLook {
            outline.onSpaceKeyPressed = { [weak coordinator] in coordinator?.parent.onRequestQuickLook() }
        } else {
            outline.onSpaceKeyPressed = nil
        }
        // 宿主只在显式选定目录模式使用「本次观察」，其余入口均保留 AppKit 默认回车行为。
        if !allowsQuickLook, lastTimestamp == .currentObservation {
            outline.onReturnKeyPressed = { [weak coordinator, weak outline] in
                guard let row = outline?.selectedRow else { return false }
                return coordinator?.drillDownFromKeyboard(at: row) ?? false
            }
        } else {
            outline.onReturnKeyPressed = nil
        }
    }

    @MainActor
    public final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var parent: RadarOutlineViewRepresentable
        weak var outlineView: RadarSpaceOutlineView?
        private var currentRootItem: RadarOutlineRowItem?
        private var lastRootNodeID: String?
        private var lastIsEnglish: Bool?
        private var previousLastTimestamp: RadarLastTimestampPresentation?
        private var isSyncingSelection = false

        init(parent: RadarOutlineViewRepresentable) {
            self.parent = parent
            super.init()
        }

        func updateRoot(_ rootNode: RadarTreeNode?, selectedNodeID: String?, isEnglish: Bool) {
            // 程序触发的换根和选择是一体的，不能将 reloadData 的临时空选择回写到地图。
            isSyncingSelection = true
            defer { isSyncingSelection = false }

            let timestampPresentationChanged = previousLastTimestamp != parent.lastTimestamp
            if lastIsEnglish != isEnglish || timestampPresentationChanged {
                lastIsEnglish = isEnglish
                previousLastTimestamp = parent.lastTimestamp
                updateColumnTitles(isEnglish: isEnglish)
            }

            if timestampPresentationChanged || rootNode?.id != lastRootNodeID || currentRootItem?.node != rootNode {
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
                    column.title = colDef.title(isEnglish: isEnglish, lastTimestamp: parent.lastTimestamp)
                }
            }
        }

        private func syncSelection(selectedNodeID: String?) {
            guard let outlineView else { return }
            // AppKit 在首次装载或换根时可延迟向数据源请求行；先准备当前根的可见页，
            // 仍由 row(forItem:) 确认行已存在，绝不为同步选择展开目录或加载下一批。
            guard let targetID = selectedNodeID,
                  let targetItem = currentRootItem?.findMaterializedRow(nodeID: targetID, prepareRootPage: true) else {
                outlineView.deselectAll(nil)
                return
            }

            let rowIndex = outlineView.row(forItem: targetItem)
            guard rowIndex >= 0 else {
                outlineView.deselectAll(nil)
                return
            }
            if outlineView.selectedRow != rowIndex {
                outlineView.selectRowIndexes(IndexSet(integer: rowIndex), byExtendingSelection: false)
                outlineView.scrollRowToVisible(rowIndex)
            }
        }

        private func loadNextPage(for parentRow: RadarOutlineRowItem) {
            guard let outlineView else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false }

            parentRow.loadNextPage()
            outlineView.reloadItem(parentRow === currentRootItem ? nil : parentRow, reloadChildren: true)
            syncSelection(selectedNodeID: parent.selectedNodeID)
        }

        func drillDownFromKeyboard(at row: Int) -> Bool {
            guard let outlineView, row >= 0, row < outlineView.numberOfRows,
                  let item = outlineView.item(atRow: row) as? RadarOutlineRowItem,
                  !item.isTruncationNotice, item.node.isDirectory else { return false }
            parent.onDrillDown(item.node.id)
            return true
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let clickedRow = outlineView.clickedRow
            guard clickedRow >= 0,
                  let rowItem = outlineView.item(atRow: clickedRow) as? RadarOutlineRowItem else {
                return
            }
            if rowItem.isTruncationNotice, let parentRow = rowItem.parentRow {
                loadNextPage(for: parentRow)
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
            guard let rowItem = item as? RadarOutlineRowItem, !rowItem.isTruncationNotice else {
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

            cellView.textField?.stringValue = cellText(for: rowItem, column: column)
            if column == .name {
                let symbolName = rowItem.isTruncationNotice
                    ? "ellipsis.circle"
                    : (rowItem.node.isDirectory ? "folder.fill" : "doc.fill")
                cellView.imageView?.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            }
            return cellView
        }

        public func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outlineView else { return }
            let selectedRow = outlineView.selectedRow
            if selectedRow >= 0, let rowItem = outlineView.item(atRow: selectedRow) as? RadarOutlineRowItem {
                if rowItem.isTruncationNotice, let parentRow = rowItem.parentRow {
                    loadNextPage(for: parentRow)
                    return
                }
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

        private func cellText(for rowItem: RadarOutlineRowItem, column: ColumnID) -> String {
            if rowItem.isTruncationNotice {
                guard column == .name else {
                    return RadarFormatting.missingPlaceholder
                }
                return parent.isEnglish
                    ? "… \(rowItem.remainingHiddenCount) more items not shown (click to load more)"
                    : "… 还有 \(rowItem.remainingHiddenCount) 项未展示（点击加载下一批）"
            }
            let node = rowItem.node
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
                return parent.lastTimestamp.text(for: node, isEnglish: parent.isEnglish)
            }
        }
    }
}
