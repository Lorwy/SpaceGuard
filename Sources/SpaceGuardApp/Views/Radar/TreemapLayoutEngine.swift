import CoreGraphics
import Foundation

/// Squarified Treemap 布局输出的单个分区矩形模型。
public struct TreemapRectItem: Sendable, Hashable, Identifiable {
    /// 与 `nodeID` 一致的唯一标识
    public var id: String { nodeID }

    /// 对应的 `RadarTreeNode.id`
    public let nodeID: String

    /// 节点名称标签
    public let label: String

    /// 实际物理占用字节数（`allocatedBytes`）
    public let allocatedBytes: Int64

    /// 在目标画布内的归一化布局矩形
    public let rect: CGRect

    /// 当前层级深度
    public let depth: Int

    /// 是否为目录节点（用于配色与交互下钻判断）
    public let isDirectory: Bool

    /// 创建 Treemap 布局矩形项。
    public init(
        nodeID: String,
        label: String,
        allocatedBytes: Int64,
        rect: CGRect,
        depth: Int,
        isDirectory: Bool
    ) {
        self.nodeID = nodeID
        self.label = label
        self.allocatedBytes = allocatedBytes
        self.rect = rect
        self.depth = depth
        self.isDirectory = isDirectory
    }
}

/// 纯 Swift 洁净室实现的 Squarified Treemap 布局引擎。
///
/// 基于 Bruls-Huizing-van Wijk Squarified Treemap 算法思想独立编写，
/// 保证在任意合法矩形画布内输出面积按 `allocatedBytes` 成比例、互不重叠且严格不越界的分区。
public enum TreemapLayoutEngine {
    private struct WeightedNode {
        let node: RadarTreeNode
        let area: Double
    }

    /// 计算子节点在指定画布矩形内的 Squarified Treemap 布局。
    /// - Parameters:
    ///   - nodes: 待布局的同级子节点数组。
    ///   - bounds: 目标画布边界矩形。
    ///   - depth: 当前展示层级深度（默认 `0`）。
    /// - Returns: 布局后的矩形项列表；若画布无效或无正占用节点则返回空数组。
    public static func layout(
        nodes: [RadarTreeNode],
        in bounds: CGRect,
        depth: Int = 0
    ) -> [TreemapRectItem] {
        guard bounds.size.width > 0,
              bounds.size.height > 0,
              bounds.origin.x.isFinite,
              bounds.origin.y.isFinite,
              bounds.size.width.isFinite,
              bounds.size.height.isFinite else {
            return []
        }
        let canvas = bounds

        // 过滤零字节或负数异常节点，并按占用降序、ID 升序确定性排列
        let validNodes = nodes
            .filter { $0.size.allocatedBytes > 0 }
            .sorted { lhs, rhs in
                if lhs.size.allocatedBytes != rhs.size.allocatedBytes {
                    return lhs.size.allocatedBytes > rhs.size.allocatedBytes
                }
                return lhs.id < rhs.id
            }

        guard !validNodes.isEmpty else {
            return []
        }

        let totalBytes = validNodes.reduce(0.0) { $0 + Double($1.size.allocatedBytes) }
        let totalCanvasArea = Double(canvas.width) * Double(canvas.height)
        guard totalBytes > 0, totalCanvasArea > 0, totalCanvasArea.isFinite else {
            return []
        }

        let weighted = validNodes.map { node in
            WeightedNode(
                node: node,
                area: totalCanvasArea * (Double(node.size.allocatedBytes) / totalBytes)
            )
        }

        var result: [TreemapRectItem] = []
        result.reserveCapacity(weighted.count)

        var remaining = canvas
        var pendingIndex = 0
        var currentRow: [WeightedNode] = []

        while pendingIndex < weighted.count {
            let shortSide = Double(min(remaining.width, remaining.height))
            guard shortSide > 0 else {
                break
            }

            let candidate = weighted[pendingIndex]
            if currentRow.isEmpty {
                currentRow.append(candidate)
                pendingIndex += 1
                continue
            }

            let currentWorst = worstAspectRatio(for: currentRow, sideLength: shortSide)
            let nextWorst = worstAspectRatio(for: currentRow + [candidate], sideLength: shortSide)

            if nextWorst <= currentWorst {
                currentRow.append(candidate)
                pendingIndex += 1
            } else {
                let rowItems = commitRow(
                    currentRow,
                    in: &remaining,
                    isFinalRow: false,
                    depth: depth
                )
                result.append(contentsOf: rowItems)
                currentRow.removeAll(keepingCapacity: true)
            }
        }

        if !currentRow.isEmpty {
            let finalItems = commitRow(
                currentRow,
                in: &remaining,
                isFinalRow: true,
                depth: depth
            )
            result.append(contentsOf: finalItems)
        }

        return result
    }

    /// 在布局结果中命中测试指定坐标点对应的分区项。
    /// - Parameters:
    ///   - point: 画布局部坐标点。
    ///   - items: Treemap 布局矩形项列表。
    /// - Returns: 命中的矩形项，未命中返回 `nil`。
    public static func hitTest(point: CGPoint, in items: [TreemapRectItem]) -> TreemapRectItem? {
        items.first { $0.rect.contains(point) }
    }

    /// 计算一行矩形在给定短边长度下的最坏纵横比（`>= 1.0`，越小越接近正方形）。
    private static func worstAspectRatio(for row: [WeightedNode], sideLength: Double) -> Double {
        guard sideLength > 0, !row.isEmpty else {
            return .infinity
        }
        let sum = row.reduce(0.0) { $0 + $1.area }
        guard sum > 0 else {
            return .infinity
        }

        var minArea = Double.infinity
        var maxArea = 0.0
        for item in row {
            if item.area < minArea { minArea = item.area }
            if item.area > maxArea { maxArea = item.area }
        }
        guard minArea > 0 else {
            return .infinity
        }

        let sideSquared = sideLength * sideLength
        let sumSquared = sum * sum
        let ratioWide = (sideSquared * maxArea) / sumSquared
        let ratioTall = sumSquared / (sideSquared * minArea)
        return max(ratioWide, ratioTall)
    }

    /// 将当前行沿 `remaining` 的较短边切出，并同步收缩 `remaining`。
    private static func commitRow(
        _ row: [WeightedNode],
        in remaining: inout CGRect,
        isFinalRow: Bool,
        depth: Int
    ) -> [TreemapRectItem] {
        guard !row.isEmpty, remaining.width > 0, remaining.height > 0 else {
            return []
        }

        let rowArea = row.reduce(0.0) { $0 + $1.area }
        var items: [TreemapRectItem] = []
        items.reserveCapacity(row.count)

        if remaining.width >= remaining.height {
            // 沿左侧垂直切出一列
            let rawWidth = rowArea / Double(remaining.height)
            let stripWidth: CGFloat
            if isFinalRow || rawWidth >= Double(remaining.width) {
                stripWidth = remaining.width
            } else {
                stripWidth = max(0, CGFloat(rawWidth))
            }

            var cursorY = remaining.minY
            for (index, entry) in row.enumerated() {
                let isLastInRow = (index == row.count - 1)
                let itemHeight: CGFloat
                if isLastInRow || stripWidth <= 0 {
                    itemHeight = max(0, remaining.maxY - cursorY)
                } else {
                    let computed = CGFloat(entry.area / Double(stripWidth))
                    itemHeight = min(max(0, computed), max(0, remaining.maxY - cursorY))
                }

                let rect = CGRect(
                    x: remaining.minX,
                    y: cursorY,
                    width: stripWidth,
                    height: itemHeight
                )
                items.append(makeRectItem(entry: entry, rect: rect, depth: depth))
                cursorY += itemHeight
            }

            let nextWidth = max(0, remaining.width - stripWidth)
            remaining = CGRect(
                x: remaining.minX + stripWidth,
                y: remaining.minY,
                width: nextWidth,
                height: remaining.height
            )
        } else {
            // 沿顶部水平切出一行
            let rawHeight = rowArea / Double(remaining.width)
            let stripHeight: CGFloat
            if isFinalRow || rawHeight >= Double(remaining.height) {
                stripHeight = remaining.height
            } else {
                stripHeight = max(0, CGFloat(rawHeight))
            }

            var cursorX = remaining.minX
            for (index, entry) in row.enumerated() {
                let isLastInRow = (index == row.count - 1)
                let itemWidth: CGFloat
                if isLastInRow || stripHeight <= 0 {
                    itemWidth = max(0, remaining.maxX - cursorX)
                } else {
                    let computed = CGFloat(entry.area / Double(stripHeight))
                    itemWidth = min(max(0, computed), max(0, remaining.maxX - cursorX))
                }

                let rect = CGRect(
                    x: cursorX,
                    y: remaining.minY,
                    width: itemWidth,
                    height: stripHeight
                )
                items.append(makeRectItem(entry: entry, rect: rect, depth: depth))
                cursorX += itemWidth
            }

            let nextHeight = max(0, remaining.height - stripHeight)
            remaining = CGRect(
                x: remaining.minX,
                y: remaining.minY + stripHeight,
                width: remaining.width,
                height: nextHeight
            )
        }

        return items
    }

    private static func makeRectItem(
        entry: WeightedNode,
        rect: CGRect,
        depth: Int
    ) -> TreemapRectItem {
        TreemapRectItem(
            nodeID: entry.node.id,
            label: entry.node.name,
            allocatedBytes: entry.node.size.allocatedBytes,
            rect: rect,
            depth: depth,
            isDirectory: entry.node.isDirectory
        )
    }
}
