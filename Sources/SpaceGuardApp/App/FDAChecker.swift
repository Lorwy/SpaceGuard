import AppKit
import Foundation
import Observation
import SpaceGuardCore

/// Full Disk Access (FDA) 探测结果（严格区分“单点可读”与“明确全盘授权确认”）。
enum FDAProbeOutcome: Sendable, Hashable {
    /// 未探测或无外部明确授权确认（保守视为未知/覆盖有限）
    case unknown
    /// 明确被拒绝或权限受限
    case denied
    /// 仅单点路径可读：不能据此推断全盘无缺口
    case singlePathReadable
    /// 已通过外部显式/完整授权校验确认全盘可读
    case explicitlyConfirmedGranted
}

/// 可观测扫描范围摘要（与 FDA 授权状态严格分离，待后续扫描引擎接入后由扫描器注入）。
enum ObservableScanScope: Sendable, Hashable {
    /// 尚未接入扫描器核验
    case unverified
    /// 仅用户可读目录（Home 与 Applications）
    case userReadableDefault
    /// 已扩展至已授权容器与选定外接卷
    case expandedWithVolumes

    /// 对应的本地化范围描述 Key。
    var titleKey: String {
        switch self {
        case .unverified:
            return "fda.scope.unverified"
        case .userReadableDefault:
            return "fda.scope.user_readable"
        case .expandedWithVolumes:
            return "fda.scope.expanded_volumes"
        }
    }
}

/// Full Disk Access (FDA) 只读探针协议，便于单元测试或后续模块注入。
protocol FDAProbe: Sendable {
    func probeOutcome() -> FDAProbeOutcome
}

/// 默认保守探针：启动及刷新时绝不主动打开敏感文件，始终保守返回 `.unknown`。
struct ConservativeDefaultFDAProbe: FDAProbe {
    init() {}

    func probeOutcome() -> FDAProbeOutcome {
        .unknown
    }
}

/// 静态注入探针，用于单元测试与 UI 预览。
struct StaticFDAProbe: FDAProbe {
    let outcome: FDAProbeOutcome

    init(outcome: FDAProbeOutcome) {
        self.outcome = outcome
    }

    func probeOutcome() -> FDAProbeOutcome {
        outcome
    }
}

/// FDA 未确认全盘覆盖时的覆盖范围缺口条目。
struct FDACoverageGap: Identifiable, Sendable, Hashable {
    let id: String
    let titleKey: String
    let descriptionKey: String
}

/// Full Disk Access 状态控制器：保守管理授权状态与可观测扫描范围，绝不凭单点探测推断全盘覆盖。
@MainActor
@Observable
final class FDAChecker {
    /// macOS 系统设置 -> 隐私与安全性 -> 完全磁盘访问权限直达链接。
    static let systemSettingsPrivacyURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )

    private let probe: any FDAProbe
    private let openURLHandler: @Sendable (URL) -> Void

    /// 最近一次探测结果（区分 `.singlePathReadable` 与 `.explicitlyConfirmedGranted`）。
    private(set) var lastProbeOutcome: FDAProbeOutcome

    /// 独立的可观测扫描范围（与授权状态分离，由外部扫描器更新）。
    var observableScope: ObservableScanScope

    init(
        probe: any FDAProbe = ConservativeDefaultFDAProbe(),
        observableScope: ObservableScanScope = .unverified,
        openURLHandler: @escaping @Sendable (URL) -> Void = { url in
            NSWorkspace.shared.open(url)
        }
    ) {
        self.probe = probe
        self.observableScope = observableScope
        self.openURLHandler = openURLHandler
        self.lastProbeOutcome = probe.probeOutcome()
    }

    /// 映射为标准化授权状态：仅 `.explicitlyConfirmedGranted` 才为 `.granted`，单点可读仍保守归为 `.notDetermined`。
    var status: FullDiskAccessStatus {
        switch lastProbeOutcome {
        case .explicitlyConfirmedGranted:
            return .granted
        case .denied:
            return .denied
        case .unknown, .singlePathReadable:
            return .notDetermined
        }
    }

    /// 是否已明确确认全盘无缺口覆盖（单点可达时仍返回 `false`）。
    var isFullCoverageConfirmed: Bool {
        lastProbeOutcome == .explicitlyConfirmedGranted
    }

    /// 是否存在覆盖范围缺口（任何未明确确认全盘授权的状态均视为存在缺口）。
    var hasCoverageGap: Bool {
        !isFullCoverageConfirmed
    }

    /// 当前授权状态对应的本地化状态文案 key。
    var statusTitleKey: String {
        switch status {
        case .granted:
            return "fda.status.granted"
        case .denied:
            return "fda.status.denied"
        case .notDetermined:
            return "fda.status.not_determined"
        }
    }

    /// 未获明确全盘授权确认时透明列出的覆盖范围缺口清单；绝不伪装成 100% 覆盖。
    var coverageGaps: [FDACoverageGap] {
        guard hasCoverageGap else {
            return []
        }
        return [
            FDACoverageGap(
                id: "userdata",
                titleKey: "fda.coverage.gap.userdata.title",
                descriptionKey: "fda.coverage.gap.userdata.desc"
            ),
            FDACoverageGap(
                id: "containers",
                titleKey: "fda.coverage.gap.containers.title",
                descriptionKey: "fda.coverage.gap.containers.desc"
            ),
            FDACoverageGap(
                id: "external",
                titleKey: "fda.coverage.gap.external.title",
                descriptionKey: "fda.coverage.gap.external.desc"
            )
        ]
    }

    /// 重新执行探测（不触碰敏感文件，也不打开系统设置）。
    func refresh() {
        lastProbeOutcome = probe.probeOutcome()
    }

    /// 更新可观测扫描范围（与授权状态独立）。
    func updateObservableScope(_ scope: ObservableScanScope) {
        observableScope = scope
    }

    /// 仅在用户明确点击按钮时，打开系统设置中的“完全磁盘访问权限”面板。
    func openSystemSettings() {
        guard let url = Self.systemSettingsPrivacyURL else {
            return
        }
        openURLHandler(url)
    }
}
