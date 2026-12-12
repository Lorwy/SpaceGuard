import Foundation
import SwiftUI

/// Treemap 顶部面包屑导航栏，支持点击任意上级目录一键回退。
public struct TreemapBreadcrumbBar: View {
    /// 从根到当前目录的面包屑路径序列
    public let breadcrumbs: [RadarTreeNode]

    /// 点击某一层级节点的回调
    public let onSelectBreadcrumb: (RadarTreeNode) -> Void

    /// 返回上一级目录的回调
    public let onNavigateUp: () -> Void

    /// 是否允许向上返回
    public let canNavigateUp: Bool

    /// 是否使用英文界面
    public let isEnglish: Bool

    /// 创建面包屑导航栏。
    public init(
        breadcrumbs: [RadarTreeNode],
        canNavigateUp: Bool,
        isEnglish: Bool = false,
        onSelectBreadcrumb: @escaping (RadarTreeNode) -> Void,
        onNavigateUp: @escaping () -> Void
    ) {
        self.breadcrumbs = breadcrumbs
        self.canNavigateUp = canNavigateUp
        self.isEnglish = isEnglish
        self.onSelectBreadcrumb = onSelectBreadcrumb
        self.onNavigateUp = onNavigateUp
    }

    /// 返回面包屑路径的可访问性摘要文本。
    nonisolated static func accessibilityPathSummary(breadcrumbs: [RadarTreeNode], isEnglish: Bool) -> String {
        guard !breadcrumbs.isEmpty else {
            return isEnglish ? "Root" : "根目录"
        }
        return breadcrumbs.map(\.name).joined(separator: " / ")
    }

    public var body: some View {
        HStack(spacing: 8) {
            Button(action: onNavigateUp) {
                Label(isEnglish ? "Up" : "返回上级", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!canNavigateUp)
            .accessibilityHint(isEnglish ? "Return to parent folder" : "返回上一级目录")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, node in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }

                        Button {
                            onSelectBreadcrumb(node)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: node.isDirectory ? "folder.fill" : "doc.fill")
                                    .font(.caption)
                                Text(node.name)
                                    .font(.caption.weight(index == breadcrumbs.count - 1 ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                index == breadcrumbs.count - 1
                                    ? Color.accentColor.opacity(0.14)
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(index == breadcrumbs.count - 1 ? .isSelected : [])
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(isEnglish ? "Folder path breadcrumbs" : "目录路径面包屑")
            .accessibilityValue(Self.accessibilityPathSummary(breadcrumbs: breadcrumbs, isEnglish: isEnglish))

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.25))
    }
}

/// 基于 SwiftUI `Canvas` 渲染的交互式空间 Treemap 面积图。
///
/// 支持单击选中节点、双击目录节点下钻进入子目录。
public struct TreemapCanvasView: View {
    @Environment(\.locale) private var locale

    /// 当前目录的子节点列表
    public let nodes: [RadarTreeNode]

    /// 当前选中的节点 ID
    public let selectedNodeID: String?

    /// 当前下钻深度
    public let depth: Int

    /// 选中节点回调
    public let onSelectNode: (String) -> Void

    /// 双击目录节点下钻回调
    public let onDrillDown: (String) -> Void

    /// 创建交互式 Treemap Canvas 视图。
    public init(
        nodes: [RadarTreeNode],
        selectedNodeID: String?,
        depth: Int,
        onSelectNode: @escaping (String) -> Void,
        onDrillDown: @escaping (String) -> Void
    ) {
        self.nodes = nodes
        self.selectedNodeID = selectedNodeID
        self.depth = depth
        self.onSelectNode = onSelectNode
        self.onDrillDown = onDrillDown
    }

    /// 返回面积图空态的本地化标题与说明文案。
    nonisolated static func emptyStateCopy(locale: Locale) -> (title: String, description: String) {
        if locale.language.languageCode?.identifier == "en" {
            return (
                "No drawable items in this folder",
                "Only folders or files with physical usage above 0 bytes are shown."
            )
        }
        return (
            "当前目录无可绘制占用条目",
            "仅展示物理占用大于 0 字节的目录或文件。"
        )
    }

    public var body: some View {
        GeometryReader { geometry in
            let canvasSize = geometry.size
            let items = TreemapLayoutEngine.layout(
                nodes: nodes,
                in: CGRect(origin: .zero, size: canvasSize),
                depth: depth
            )

            ZStack {
                if items.isEmpty {
                    let emptyCopy = Self.emptyStateCopy(locale: locale)
                    ContentUnavailableView(
                        emptyCopy.title,
                        systemImage: "square.grid.3x3",
                        description: Text(emptyCopy.description)
                    )
                } else {
                    Canvas { context, size in
                        drawTreemap(items: items, in: &context, canvasSize: size)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: locale.language.languageCode?.identifier == "en"
                                             ? "Space map" : "空间地图"))
                    .accessibilityValue(Text(verbatim: Self.accessibleSummary(items: items, locale: locale)))
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture(count: 2)
                            .onEnded { value in
                                if let hit = TreemapLayoutEngine.hitTest(point: value.location, in: items) {
                                    onSelectNode(hit.nodeID)
                                    if hit.isDirectory {
                                        onDrillDown(hit.nodeID)
                                    }
                                }
                            }
                    )
                    .simultaneousGesture(
                        SpatialTapGesture(count: 1)
                            .onEnded { value in
                                if let hit = TreemapLayoutEngine.hitTest(point: value.location, in: items) {
                                    onSelectNode(hit.nodeID)
                                }
                            }
                    )
                }
            }
        }
    }

    /// 只报告 Canvas 实际绘制的同层条目，不外推到目录总量、整卷或可释放字节。
    nonisolated static func accessibleSummary(items: [TreemapRectItem], locale: Locale) -> String {
        let isEnglish = locale.language.languageCode?.identifier == "en"
        let navigation = isEnglish
            ? "Use the directory tree below to select items or open a folder."
            : "请使用下方目录树选择条目或下钻。"
        var total = 0.0
        var top: [TreemapRectItem] = []
        for item in items where item.allocatedBytes > 0 && Self.drawnRect(item) != nil {
            total += Double(item.allocatedBytes)
            let index = top.firstIndex {
                item.allocatedBytes > $0.allocatedBytes
                    || (item.allocatedBytes == $0.allocatedBytes && item.nodeID.utf8.lexicographicallyPrecedes($0.nodeID.utf8))
            } ?? top.endIndex
            if index < 3 {
                top.insert(item, at: index)
                if top.count > 3 { top.removeLast() }
            }
        }
        guard total > 0 else {
            return (isEnglish ? "No visible items in this map. " : "当前地图没有绘制条目。") + navigation
        }
        let entries = top.map { item in
            let share = Double(item.allocatedBytes) / total
            // 小于显示精度时避免把正占用朗读为零。
            let percent = share < 0.001
                ? (isEnglish ? "less than 0.1%" : "小于 0.1%")
                : share.formatted(.percent.precision(.fractionLength(0...1)).locale(locale))
            return "\(item.label): \(percent)"
        }.joined(separator: isEnglish ? "; " : "；")
        return isEnglish
            ? "Largest shares of the allocated space shown in this map: \(entries). \(navigation)"
            : "当前地图所绘制条目的主要物理占用比例：\(entries)。\(navigation)"
    }

    private nonisolated static func drawnRect(_ item: TreemapRectItem) -> CGRect? {
        let inset = item.rect.insetBy(dx: 1.5, dy: 1.5)
        return inset.width > 1 && inset.height > 1 ? inset : nil
    }

    private func drawTreemap(
        items: [TreemapRectItem],
        in context: inout GraphicsContext,
        canvasSize: CGSize
    ) {
        let _ = canvasSize
        for (index, item) in items.enumerated() {
            guard let insetRect = Self.drawnRect(item) else { continue }

            let isSelected = (item.nodeID == selectedNodeID)
            let path = RoundedRectangle(cornerRadius: 4).path(in: insetRect)
            let fillColor = tileColor(for: item, index: index, isSelected: isSelected)

            context.fill(path, with: .color(fillColor))
            context.stroke(
                path,
                with: .color(isSelected ? Color.accentColor : Color.primary.opacity(0.22)),
                lineWidth: isSelected ? 2.2 : 0.8
            )

            // 仅在矩形尺寸足够容纳文字时绘制名称与占用大小
            if insetRect.width >= 68, insetRect.height >= 28 {
                let titleText = Text(item.label)
                    .font(.caption.weight(.medium))
                    .foregroundColor(.primary)
                context.draw(
                    titleText,
                    in: CGRect(
                        x: insetRect.minX + 6,
                        y: insetRect.minY + 4,
                        width: insetRect.width - 12,
                        height: 16
                    )
                )

                if insetRect.height >= 44 {
                    let sizeText = Text(RadarFormatting.formatBytes(item.allocatedBytes))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    context.draw(
                        sizeText,
                        in: CGRect(
                            x: insetRect.minX + 6,
                            y: insetRect.minY + 21,
                            width: insetRect.width - 12,
                            height: 14
                        )
                    )
                }
            }
        }
    }

    private func tileColor(for item: TreemapRectItem, index: Int, isSelected: Bool) -> Color {
        let baseHue: Double = item.isDirectory ? 0.56 : 0.08
        let hueOffset = Double(index % 7) * 0.045
        let hue = (baseHue + hueOffset).truncatingRemainder(dividingBy: 1.0)
        let saturation = isSelected ? 0.62 : 0.40
        let brightness = isSelected ? 0.85 : 0.78
        return Color(hue: hue, saturation: saturation, brightness: brightness).opacity(isSelected ? 0.42 : 0.28)
    }
}
