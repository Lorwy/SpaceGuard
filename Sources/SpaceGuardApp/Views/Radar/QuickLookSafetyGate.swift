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
    /// 交付前实时复核发现底层文件身份 `(volumeID, fileID)` 已漂移
    case identityDrifted(expected: FileIdentity, actual: FileIdentity)
    /// 交付前实时元数据复核失败（文件不存在、权限变化或 I/O 失败）
    case liveVerificationFailed(String)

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
        case .identityDrifted(let expected, let actual):
            return "实时复核发现文件底层身份已变化（预期 \(expected.volumeID):\(expected.fileID)，实际 \(actual.volumeID):\(actual.fileID)），已立即撤销预览。"
        case .liveVerificationFailed(let message):
            return "实时元数据复核失败（\(message)），已撤销 Quick Look 交付。"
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

/// Quick Look 预览静态门禁策略（基于扫描节点快照的快速预检）。
public enum QuickLookPreviewPolicy {
    /// 评估指定树节点是否满足静态安全门禁。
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

/// Quick Look 交付前实时证据复核器抽象（支持真实 POSIX 采样器与测试替身注入）。
public protocol QuickLookLiveVerifier: Sendable {
    /// 在向系统 `QLPreviewPanel` 交付前实时复核目标文件的身份、类型、权限、云占位状态与路径一致性。
    func verify(node: RadarTreeNode) -> QuickLookPreviewDecision
}

/// 基于 `SpaceGuardScanner.FileSystemSampling` 的实时复核实现（在 TN3150 防实体化护栏下执行 `lstat` 不跟随符号链接）。
public struct ScannerQuickLookLiveVerifier: QuickLookLiveVerifier, Sendable {
    private let sampler: any FileSystemSampling

    /// 创建基于只读采样器的实时复核器。
    /// - Parameter sampler: 文件系统采样器，默认使用 `LocalPosixFileSystemSampler()`。
    public init(sampler: any FileSystemSampling = LocalPosixFileSystemSampler()) {
        self.sampler = sampler
    }

    public func verify(node: RadarTreeNode) -> QuickLookPreviewDecision {
        let staticDecision = QuickLookPreviewPolicy.evaluate(node)
        guard case .allowed = staticDecision else {
            return staticDecision
        }

        let canonicalPath = sampler.canonicalizeRootPath(node.path)
        guard canonicalPath == node.path || !canonicalPath.isEmpty else {
            let reason = QuickLookDenialReason.resolvedURLNotConfirmed
            return .denied(reasons: [reason], summary: reason.localizedReason)
        }

        switch sampler.sampleMetadata(at: node.path, observedAt: Date()) {
        case .failure(let error):
            let reason = QuickLookDenialReason.liveVerificationFailed(error.localizedDescription)
            return .denied(reasons: [reason], summary: reason.localizedReason)

        case .success(let live):
            var reasons: [QuickLookDenialReason] = []
            if live.fileType != .regularFile {
                reasons.append(.notRegularFile(live.fileType))
            }
            if live.permissionState != .accessible {
                reasons.append(.permissionNotAccessible(live.permissionState))
            }
            if live.datalessState != .local {
                reasons.append(.notLocallyResident(live.datalessState))
            }
            if live.identity != node.identity {
                reasons.append(.identityDrifted(expected: node.identity, actual: live.identity))
            }

            if reasons.isEmpty {
                return .allowed(url: URL(fileURLWithPath: node.path, isDirectory: false))
            }
            let summary = reasons.map(\.localizedReason).joined(separator: " ")
            return .denied(reasons: reasons, summary: summary)
        }
    }
}

/// `QLPreviewPanel` 只读预览协调器（每次向系统交付前均执行实时证据复核）。
@MainActor
public final class QuickLookCoordinator: NSObject, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let liveVerifier: any QuickLookLiveVerifier

    /// 当前待预览节点（每次数据源回调时再次实时复核）
    private var pendingNode: RadarTreeNode?

    /// 当前已通过实时复核的预览文件 URL（未通过或被撤销时为 `nil`）
    private(set) var currentPreviewURL: URL?

    /// 最近一次门禁裁决结果（用于在界面上展示拦截或撤销原因）
    private(set) var lastDecision: QuickLookPreviewDecision?

    /// 创建 Quick Look 预览协调器。
    /// - Parameter liveVerifier: 交付前实时复核器，默认使用 `ScannerQuickLookLiveVerifier()`。
    public init(liveVerifier: any QuickLookLiveVerifier = ScannerQuickLookLiveVerifier()) {
        self.liveVerifier = liveVerifier
        super.init()
    }

    /// 在执行静态门禁与实时证据复核后尝试打开 `QLPreviewPanel`；任一环节不通过均立即拒绝。
    /// - Parameter node: 待预览节点。
    /// - Returns: 本次门禁裁决结果。
    @discardableResult
    public func previewIfAllowed(_ node: RadarTreeNode) -> QuickLookPreviewDecision {
        let decision = liveVerifier.verify(node: node)
        lastDecision = decision

        switch decision {
        case .allowed(let url):
            pendingNode = node
            currentPreviewURL = url
            presentPreviewPanel()
        case .denied:
            revokePreview(with: decision)
        }
        return decision
    }

    /// 关闭当前 `QLPreviewPanel` 并清空只读数据源。
    public func clearPreview() {
        pendingNode = nil
        currentPreviewURL = nil
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            panel.reloadData()
            panel.orderOut(nil)
        }
    }

    private func revokePreview(with decision: QuickLookPreviewDecision) {
        pendingNode = nil
        currentPreviewURL = nil
        lastDecision = decision
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            panel.reloadData()
            panel.orderOut(nil)
        }
    }

    private func verifyPendingNodeForDelivery() -> URL? {
        guard let node = pendingNode else {
            currentPreviewURL = nil
            return nil
        }
        let decision = liveVerifier.verify(node: node)
        lastDecision = decision
        switch decision {
        case .allowed(let url):
            currentPreviewURL = url
            return url
        case .denied:
            revokePreview(with: decision)
            return nil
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
        verifyPendingNodeForDelivery() == nil ? 0 : 1
    }

    public func previewPanel(_ panel: QLPreviewPanel?, previewItemAt index: Int) -> (any QLPreviewItem)? {
        guard index == 0, let verifiedURL = verifyPendingNodeForDelivery() else {
            return nil
        }
        return verifiedURL as NSURL
    }
}
