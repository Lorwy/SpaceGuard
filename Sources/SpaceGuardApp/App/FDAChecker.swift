import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore

/// Full Disk Access (FDA) 探测结果（仅反映系统授权状态本身，不代表实际扫描覆盖）。
enum FDAProbeOutcome: Sendable, Hashable {
    /// 未探测或无外部明确授权确认（保守视为未知）
    case unknown
    /// 明确被拒绝或权限受限
    case denied
    /// 仅单点路径可读：不能据此推断授权已授予或全盘无缺口
    case singlePathReadable
    /// 外部显式确认系统已授予 FDA 授权（仍不自动等于扫描已完整覆盖）
    case explicitlyConfirmedGranted
}

/// 扫描证据驱动的可观测扫描范围（与 FDA 授权状态彻底分离，仅由扫描引擎实测证据更新）。
enum ObservableScanScope: Sendable, Hashable {
    /// 尚未扫描，实际覆盖未知
    case unverified
    /// 仅覆盖用户可读目录（部分覆盖，存在未覆盖或受限范围）
    case userReadableDefault
    /// 已扩展扫描，但扫描证据显示仍存在受限或跳过目录（部分覆盖）
    case expandedPartial
    /// 扫描证据已明确确认选定范围完整覆盖
    case verifiedComplete

    /// 对应的本地化范围描述 Key。
    var titleKey: String {
        switch self {
        case .unverified:
            return "fda.scope.unverified"
        case .userReadableDefault:
            return "fda.scope.user_readable"
        case .expandedPartial:
            return "fda.scope.expanded_partial"
        case .verifiedComplete:
            return "fda.scope.verified_complete"
        }
    }
}

/// Full Disk Access (FDA) 只读探针协议，便于单元测试或后续模块注入。
protocol FDAProbe: Sendable {
    func probeOutcome() -> FDAProbeOutcome
}

/// 默认保守探针：用于单元测试隔离，启动及刷新时绝不触碰本机路径，始终返回 `.unknown`。
struct ConservativeDefaultFDAProbe: FDAProbe {
    init() {}

    func probeOutcome() -> FDAProbeOutcome {
        .unknown
    }
}

/// 真实 macOS 系统 Full Disk Access (TCC `kTCCServiceSystemPolicyAllFiles`) 只读探针：
/// - 仅使用 `open(..., O_RDONLY | O_NONBLOCK | O_CLOEXEC)` 检测是否被内核 TCC 放行并立即 `close`；
/// - 绝不读取任何文件内容、绝不触发云端占位下载、绝不写入磁盘；
/// - 优先探测每个 macOS 均存在且严格受 FDA 门禁保护的 TCC 数据库与 Time Machine 配置文件。
struct LiveSystemFDAProbe: FDAProbe {
    typealias FileOpener = @Sendable (String) -> (fd: Int32, errnoCode: Int32)

    let probePaths: [String]
    private let openFile: FileOpener

    init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        probePaths: [String]? = nil,
        openFile: @escaping FileOpener = LiveSystemFDAProbe.defaultOpenReadOnly
    ) {
        self.probePaths = probePaths ?? [
            homeDirectory + "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Preferences/com.apple.TimeMachine.plist",
            homeDirectory + "/Library/Safari/Bookmarks.plist"
        ]
        self.openFile = openFile
    }

    static func defaultOpenReadOnly(_ path: String) -> (fd: Int32, errnoCode: Int32) {
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if fd >= 0 {
            _ = Darwin.close(fd)
            return (fd, 0)
        }
        return (-1, errno)
    }

    func probeOutcome() -> FDAProbeOutcome {
        var sawPermissionDenied = false
        for path in probePaths {
            let result = openFile(path)
            if result.fd >= 0 {
                return .explicitlyConfirmedGranted
            }
            if result.errnoCode == EPERM || result.errnoCode == EACCES {
                sawPermissionDenied = true
            }
        }
        return sawPermissionDenied ? .denied : .unknown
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

/// 覆盖范围缺口或未核验说明条目。
struct FDACoverageGap: Identifiable, Sendable, Hashable {
    let id: String
    let titleKey: String
    let descriptionKey: String
}

/// Full Disk Access 状态控制器：彻底解耦「授权状态」与「实际扫描覆盖证据」。
@MainActor
@Observable
final class FDAChecker {
    /// macOS 系统设置 -> 隐私与安全性 -> 完全磁盘访问权限直达链接。
    static let systemSettingsPrivacyURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )

    private let probe: any FDAProbe
    private let openURLHandler: @Sendable (URL) -> Void

    /// 最近一次探测结果（仅影响授权状态 `status`）。
    private(set) var lastProbeOutcome: FDAProbeOutcome

    /// 扫描证据驱动的可观测扫描范围（与授权状态独立，决定实际覆盖是否完整）。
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

    /// 授权状态：仅反映系统授权本身，绝不代表实际扫描覆盖。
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

    /// 是否已由扫描证据明确确认完整覆盖（完全取自 `observableScope`，授权本身绝不触发为 `true`）。
    var isFullCoverageConfirmed: Bool {
        observableScope == .verifiedComplete
    }

    /// 是否存在未知覆盖或覆盖缺口（未扫描或仅部分覆盖时始终为 `true`）。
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

    /// 覆盖状态横幅文案 key：完全由实际扫描证据与授权缺口共同决定，绝不因仅获授权就展示完整覆盖。
    var coverageBannerKey: String {
        if isFullCoverageConfirmed {
            return "fda.coverage.full"
        }
        if observableScope == .unverified {
            return "fda.coverage.unverified_banner"
        }
        return "fda.coverage.limited_banner"
    }

    /// 覆盖范围缺口与待核验说明清单：未确认完整扫描证据时始终保留相应提示。
    var coverageGaps: [FDACoverageGap] {
        guard hasCoverageGap else {
            return []
        }

        var gaps: [FDACoverageGap] = []

        if observableScope == .unverified {
            gaps.append(
                FDACoverageGap(
                    id: "scan_pending",
                    titleKey: "fda.coverage.gap.scan_pending.title",
                    descriptionKey: "fda.coverage.gap.scan_pending.desc"
                )
            )
        } else if observableScope == .userReadableDefault || observableScope == .expandedPartial {
            gaps.append(
                FDACoverageGap(
                    id: "partial_scope",
                    titleKey: "fda.coverage.gap.partial_scope.title",
                    descriptionKey: "fda.coverage.gap.partial_scope.desc"
                )
            )
        }

        if status != .granted {
            gaps.append(contentsOf: [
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
            ])
        }

        return gaps
    }

    /// 重新执行探测（不触碰敏感文件，也不打开系统设置）。
    func refresh() {
        lastProbeOutcome = probe.probeOutcome()
    }

    /// 更新扫描证据驱动的可观测扫描范围（与授权状态独立）。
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
