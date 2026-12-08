import AppKit
import Foundation
import Quartz
import SpaceGuardCore
import SpaceGuardScanner

/// Quick Look 预览安全门禁拒绝原因。
public enum QuickLookDenialReason: Sendable, Hashable {
    /// 非普通文件（例如目录、符号链接或特殊设备文件）
    case notRegularFile(FileEntryType)
    /// 权限未确认可访问（拒绝、SIP、需 FDA 或未知）
    case permissionNotAccessible(PermissionState)
    /// 非本地驻留文件（云占位 `.dataless` 或状态 `.unknown`）
    case notLocallyResident(DatalessState)
    /// 本地文件 URL 尚未在安全扫描边界内确认解析
    case resolvedURLNotConfirmed
    /// 路径为空或无法构造有效的本地文件 URL
    case invalidFileURL(String)

    /// 对应的中文拦截说明。
    public var localizedReason: String {
        switch self {
        case .notRegularFile(let entryType):
            return "仅普通文件支持 Quick Look 预览（当前类型：\(entryType.rawValue)），避免对目录或符号链接触发读取。"
        case .permissionNotAccessible(let state):
            return "权限未确认可访问（\(RadarFormatting.permissionDescription(state))），已阻止 Quick Look 访问。"
        case .notLocallyResident(let state):
            return "文件尚未确认本地驻留（\(RadarFormatting.datalessDescription(state))），禁止触发读取或 iCloud 下载。"
        case .resolvedURLNotConfirmed:
            return "文件路径解析尚未确认，出于安全门禁已阻止 Quick Look 打开。"
        case .invalidFileURL(let path):
            return "无效的文件路径「\(path)」，无法安全构造本地预览 URL。"
        }
    }
}

/// Quick Look 预览安全门禁裁决结果。
public enum QuickLookPreviewDecision: Sendable, Hashable {
    /// 允许对已确认安全的本地普通文件执行只读预览
    case allowed(url: URL)
    /// 门禁拦截，绝不触发任何文件读取或云占位下载
    case denied(reasons: [QuickLookDenialReason], summary: String)

    /// 是否允许打开 Quick Look 预览。
    public var isAllowed: Bool {
        if case .allowed = self {
            return true
        }
        return false
    }

    /// 被拒绝时的中文说明；允许时返回 `nil`。
    public var denialMessage: String? {
        if case .denied(_, let summary) = self {
            return summary
        }
        return nil
    }
}

/// Quick Look 预览安全门禁策略。
///
/// 严格遵循安全铁律：仅当节点同时满足
/// 1. `entryType == .regularFile`（普通文件，非目录/符号链接）
/// 2. `permissionState == .accessible`（#3 已确认可访问）
/// 3. `datalessState == .local`（已确认本地驻留）
/// 4. `isResolvedFileURLConfirmed == true`（路径解析已确认）
/// 时才允许触发 `QLPreviewPanel`，否则一律拦截并仅返回原因说明。
public enum QuickLookPreviewPolicy {
    /// 评估指定树节点是否允许触发 Quick Look 预览。
    /// - Parameter node: 空间地图只读树节点。
    /// - Returns: 安全门禁裁决结果。
    public static func evaluate(_ node: RadarTreeNode) -> QuickLookPreviewDecision {
        var reasons: [QuickLookDenialReason] = []

        if node.entryType != .regularFile {
            reasons.append(.notRegularFile(node.entryType))
        }
        if node.permissionState != .accessible {
            reasons.append(.permissionNotAccessible(node.permissionState))
        }
        if node.datalessState != .local {
            reasons.append(.notLocallyResident(node.datalessState))
        }
        if !node.isResolvedFileURLConfirmed {
            reasons.append(.resolvedURLNotConfirmed)
        }

        let trimmedPath = node.path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPath.isEmpty || !trimmedPath.hasPrefix("/") {
            reasons.append(.invalidFileURL(node.path))
        }

        if reasons.isEmpty {
            let fileURL = URL(fileURLWithPath: node.path, isDirectory: false)
            return .allowed(url: fileURL)
        }

        let summary = reasons.map(\.localizedReason).joined(separator: " ")
        return .denied(reasons: reasons, summary: summary)
    }
}

/// `QLPreviewPanel` 只读预览协调器（受 `QuickLookPreviewPolicy` 严格保护）。
@MainActor
public final class QuickLookCoordinator: NSObject, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    /// 当前已通过安全门禁的预览文件 URL（未通过时保持为 `nil`）
    private(set) var currentPreviewURL: URL?

    /// 最近一次门禁裁决结果（用于在界面上展示拦截原因）
    private(set) var lastDecision: QuickLookPreviewDecision?

    /// 创建 Quick Look 预览协调器。
    public override init() {
        super.init()
    }

    /// 在执行安全门禁评估后尝试打开 `QLPreviewPanel`；门禁不通过时绝不触发系统面板或文件读取。
    /// - Parameter node: 待预览节点。
    /// - Returns: 本次门禁裁决结果。
    @discardableResult
    public func previewIfAllowed(_ node: RadarTreeNode) -> QuickLookPreviewDecision {
        let decision = QuickLookPreviewPolicy.evaluate(node)
        lastDecision = decision

        switch decision {
        case .allowed(let url):
            currentPreviewURL = url
            presentPreviewPanel()
        case .denied:
            currentPreviewURL = nil
        }
        return decision
    }

    /// 关闭当前 `QLPreviewPanel` 并清空只读数据源。
    public func clearPreview() {
        currentPreviewURL = nil
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            panel.reloadData()
        }
    }

    private func presentPreviewPanel() {
        guard let panel = QLPreviewPanel.shared() else {
            return
        }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: - QLPreviewPanelDataSource

    public func numberOfPreviewItems(in panel: QLPreviewPanel?) -> Int {
        currentPreviewURL == nil ? 0 : 1
    }

    public func previewPanel(_ panel: QLPreviewPanel?, previewItemAt index: Int) -> (any QLPreviewItem)? {
        guard index == 0, let url = currentPreviewURL else {
            return nil
        }
        return url as NSURL
    }
}
