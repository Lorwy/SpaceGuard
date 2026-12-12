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
    /// 已通过只读安全门禁校验（系统面板是否开放由协调器策略决定）
    case allowed(url: URL)
    /// 门禁拦截，绝不触发任何文件读取或云占位下载
    case denied(reasons: [QuickLookDenialReason], summary: String)

    /// 是否通过安全门禁校验。
    public var isAllowed: Bool {
        if case .allowed = self {
            return true
        }
        return false
    }

    /// 被拒绝时的中文说明；通过时返回 `nil`。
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
    /// 实时复核目标文件的身份、类型、权限、云占位状态与路径一致性。
    func verify(node: RadarTreeNode) -> QuickLookPreviewDecision
}

/// 规范路径正面确认结果：明确区分「已正面确认」与「无法确认」。
/// 现有 `FileSystemSampling.canonicalizeRootPath(_:)` 返回非可选 `String`，解析失败时会静默回退原路径，
/// 无法提供正面确认证据；待共享扫描器补充显式成功/失败契约后再接入默认采样器。
enum CanonicalPathConfirmation: Sendable, Equatable {
    case confirmed(String)
    case unconfirmed
}

/// 基于 `SpaceGuardScanner.FileSystemSampling` 的实时复核实现（在 TN3150 防实体化护栏下执行 `lstat` 不跟随符号链接）。
public struct ScannerQuickLookLiveVerifier: QuickLookLiveVerifier, Sendable {
    typealias CanonicalPathResolver = @Sendable (String) -> CanonicalPathConfirmation

    private let sampler: any FileSystemSampling
    private let resolveCanonicalPath: CanonicalPathResolver

    /// 默认构造：由于现有 `FileSystemSampling.canonicalizeRootPath(_:)` 在解析失败时仍可能回传原路径，
    /// 缺少显式成功/失败契约前默认保持 `.unconfirmed`（fail-closed），绝不把相同字符串当作已确认证据。
    public init(sampler: any FileSystemSampling = LocalPosixFileSystemSampler()) {
        self.sampler = sampler
        self.resolveCanonicalPath = { _ in .unconfirmed }
    }

    /// 供具备正面规范路径确认证据的调用方与测试注入。
    init(
        sampler: any FileSystemSampling,
        resolveCanonicalPath: @escaping CanonicalPathResolver
    ) {
        self.sampler = sampler
        self.resolveCanonicalPath = resolveCanonicalPath
    }

    /// 严格校验规范路径结构：必须为绝对路径、非根、不含 `\0` 或控制字符、无空段（双斜杠/末尾斜杠）或 `.` / `..` 段。
    private static func hasConfirmedCanonicalStructure(_ path: String) -> Bool {
        guard !path.isEmpty,
              path.hasPrefix("/"),
              path != "/",
              !path.utf8.contains(0),
              path.rangeOfCharacter(from: .controlCharacters) == nil else {
            return false
        }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return !segments.isEmpty && segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// 交付前只读复核：先校验路径结构，再要求正面确认的规范路径与记录路径字节一致（不做字符串重写绕过）；
    /// 该门禁仅用于防止误判，不等同于开启系统面板或证明交付阶段同一对象原子性。
    public func verify(node: RadarTreeNode) -> QuickLookPreviewDecision {
        let staticDecision = QuickLookPreviewPolicy.evaluate(node)
        guard case .allowed = staticDecision else {
            return staticDecision
        }

        // 先验结构，不合格路径在调用任何路径解析或元数据采样前直接拒绝。
        guard Self.hasConfirmedCanonicalStructure(node.path) else {
            let reason = QuickLookDenialReason.resolvedURLNotConfirmed
            return .denied(reasons: [reason], summary: reason.localizedReason)
        }

        guard case let .confirmed(canonicalPath) = resolveCanonicalPath(node.path),
              Self.hasConfirmedCanonicalStructure(canonicalPath),
              canonicalPath.utf8.elementsEqual(node.path.utf8) else {
            let reason = QuickLookDenialReason.resolvedURLNotConfirmed
            return .denied(reasons: [reason], summary: reason.localizedReason)
        }

        switch sampler.sampleMetadata(at: canonicalPath, observedAt: Date()) {
        case .failure(let error):
            let reason = QuickLookDenialReason.liveVerificationFailed(error.localizedDescription)
            return .denied(reasons: [reason], summary: reason.localizedReason)

        case .success(let live):
            var reasons: [QuickLookDenialReason] = []
            if !live.path.utf8.elementsEqual(canonicalPath.utf8) {
                reasons.append(.resolvedURLNotConfirmed)
            }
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
                return .allowed(url: URL(fileURLWithPath: canonicalPath, isDirectory: false))
            }
            let summary = reasons.map(\.localizedReason).joined(separator: " ")
            return .denied(reasons: reasons, summary: summary)
        }
    }
}

/// 可注入的 Quick Look 面板控制器抽象（用于隔离真实 `QLPreviewPanel` 与测试假面板）。
@MainActor
public protocol QuickLookPanelControlling: AnyObject {
    /// 打开或展示预览面板
    func present(dataSource: any QLPreviewPanelDataSource, delegate: any QLPreviewPanelDelegate)
    /// 刷新面板数据源
    func reload()
    /// 关闭并退出预览面板
    func close()
}

/// 保守禁用的空面板控制器：现阶段绝不触碰真实系统 `QLPreviewPanel`。
@MainActor
public final class DisabledQuickLookPanelController: QuickLookPanelControlling {
    public init() {}
    public func present(dataSource: any QLPreviewPanelDataSource, delegate: any QLPreviewPanelDelegate) {}
    public func reload() {}
    public func close() {}
}

/// `QLPreviewPanel` 只读预览协调器。
///
/// 现阶段默认 `isSystemPanelEnabled == false`，仅执行只读安全门禁预览校验并保留裁决结果，
/// 绝不向系统 `QLPreviewPanel` 打开或交付真实文件 URL；在测试中可注入假面板控制器验证完整生命周期。
@MainActor
public final class QuickLookCoordinator: NSObject, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let liveVerifier: any QuickLookLiveVerifier
    private let panelController: any QuickLookPanelControlling

    /// 是否启用面板交付（生产环境默认 `false` 保守禁用系统级文件预览面板）
    public let isSystemPanelEnabled: Bool

    /// 当前待预览节点（每次复核时校验）
    private(set) var pendingNode: RadarTreeNode?

    /// 当前已登记的预览文件 URL（禁用系统面板、未通过或被撤销时为 `nil`）
    private(set) var currentPreviewURL: URL?

    /// 最近一次门禁裁决结果（用于在界面上展示拦截或撤销原因）
    private(set) var lastDecision: QuickLookPreviewDecision?

    /// 创建 Quick Look 预览协调器。
    /// - Parameters:
    ///   - liveVerifier: 实时元数据复核器，默认使用 `ScannerQuickLookLiveVerifier()`。
    ///   - isSystemPanelEnabled: 是否开放面板交付，默认 `false` 保守禁用真实系统面板。
    ///   - panelController: 可注入的面板控制器（默认使用保守禁用控制器）。
    public init(
        liveVerifier: any QuickLookLiveVerifier = ScannerQuickLookLiveVerifier(),
        isSystemPanelEnabled: Bool = false,
        panelController: (any QuickLookPanelControlling)? = nil
    ) {
        self.liveVerifier = liveVerifier
        self.isSystemPanelEnabled = isSystemPanelEnabled
        self.panelController = panelController ?? DisabledQuickLookPanelController()
        super.init()
    }

    /// 执行安全门禁实时校验；仅当 `isSystemPanelEnabled == true` 且校验通过时才登记并打开面板。
    @discardableResult
    public func previewIfAllowed(_ node: RadarTreeNode) -> QuickLookPreviewDecision {
        let decision = liveVerifier.verify(node: node)
        lastDecision = decision

        guard isSystemPanelEnabled else {
            // 系统级面板保守禁用：仅保留校验结果，绝不登记或交付 URL 给系统面板
            pendingNode = nil
            currentPreviewURL = nil
            return decision
        }

        switch decision {
        case .allowed(let url):
            pendingNode = node
            currentPreviewURL = url
            panelController.present(dataSource: self, delegate: self)
        case .denied:
            clearPreview(keepingDecision: decision)
        }
        return decision
    }

    /// 主动在回调之外重新校验当前激活的预览项；一旦漂移则立即撤销并关闭面板。
    @discardableResult
    public func revalidateActivePreview() -> QuickLookPreviewDecision? {
        guard let node = pendingNode else {
            return nil
        }
        let decision = liveVerifier.verify(node: node)
        lastDecision = decision
        if !decision.isAllowed {
            clearPreview(keepingDecision: decision)
        }
        return decision
    }

    /// 主动清理或撤销当前预览状态并关闭面板（切换目录、改选中项、视图退出时调用）。
    public func clearPreview() {
        clearPreview(keepingDecision: lastDecision)
    }

    private func clearPreview(keepingDecision decision: QuickLookPreviewDecision?) {
        let hadActivePanel = (pendingNode != nil || currentPreviewURL != nil)
        pendingNode = nil
        currentPreviewURL = nil
        lastDecision = decision
        if isSystemPanelEnabled && hadActivePanel {
            panelController.close()
        }
    }

    /// 数据源回调内只读复核：严禁在回调内同步调用 `reload()` 或 `close()` 避免重入。
    private func verifyPendingNodeForDeliveryWithoutPanelMutation() -> URL? {
        guard isSystemPanelEnabled, let node = pendingNode else {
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
            pendingNode = nil
            currentPreviewURL = nil
            return nil
        }
    }

    // MARK: - QLPreviewPanelDataSource

    public func numberOfPreviewItems(in panel: QLPreviewPanel?) -> Int {
        verifyPendingNodeForDeliveryWithoutPanelMutation() == nil ? 0 : 1
    }

    public func previewPanel(_ panel: QLPreviewPanel?, previewItemAt index: Int) -> (any QLPreviewItem)? {
        guard index == 0, let verifiedURL = verifyPendingNodeForDeliveryWithoutPanelMutation() else {
            return nil
        }
        return verifiedURL as NSURL
    }
}
