import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore

/// Full Disk Access (FDA) 只读探针协议，便于单元测试注入状态。
protocol FDAProbe: Sendable {
    func probeStatus() -> FullDiskAccessStatus
}

/// 默认系统 FDA 只读探针：仅通过只读 `open(..., O_RDONLY)` / `access(..., R_OK)` 检测受 TCC 保护路径。
/// 绝不自动修改系统安全设置、绝不触发写入或删除。
struct SystemFDAProbe: FDAProbe {
    private let candidatePaths: [String]

    init(candidatePaths: [String] = SystemFDAProbe.defaultCandidatePaths()) {
        self.candidatePaths = candidatePaths
    }

    static func defaultCandidatePaths() -> [String] {
        let home = NSHomeDirectory()
        return [
            "\(home)/Library/Application Support/com.apple.TCC/TCC.db",
            "\(home)/Library/Safari/Bookmarks.plist",
            "\(home)/Library/Mail"
        ]
    }

    func probeStatus() -> FullDiskAccessStatus {
        var sawPermissionDenied = false

        for path in candidatePaths {
            let fd = open(path, O_RDONLY)
            if fd >= 0 {
                close(fd)
                return .granted
            }
            let code = errno
            if code == EACCES || code == EPERM {
                sawPermissionDenied = true
            }
        }

        return sawPermissionDenied ? .denied : .notDetermined
    }
}

/// 静态注入 FDA 状态的探针，用于单元测试与 UI 预览。
struct StaticFDAProbe: FDAProbe {
    let status: FullDiskAccessStatus

    init(status: FullDiskAccessStatus) {
        self.status = status
    }

    func probeStatus() -> FullDiskAccessStatus {
        status
    }
}

/// FDA 未授权时的扫描覆盖范围缺口条目。
struct FDACoverageGap: Identifiable, Sendable, Hashable {
    let id: String
    let titleKey: String
    let descriptionKey: String
}

/// Full Disk Access 状态控制器，负责探测权限、暴露覆盖缺口并打开系统设置。
@MainActor
@Observable
final class FDAChecker {
    /// macOS 系统设置 -> 隐私与安全性 -> 完全磁盘访问权限直达链接。
    static let systemSettingsPrivacyURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )

    private let probe: any FDAProbe
    private let openURLHandler: @Sendable (URL) -> Void

    /// 当前 FDA 探测状态。
    private(set) var status: FullDiskAccessStatus

    init(
        probe: any FDAProbe = SystemFDAProbe(),
        openURLHandler: @escaping @Sendable (URL) -> Void = { url in
            NSWorkspace.shared.open(url)
        }
    ) {
        self.probe = probe
        self.openURLHandler = openURLHandler
        self.status = probe.probeStatus()
    }

    /// 是否存在覆盖范围缺口（仅 `.granted` 时无受 TCC 阻塞的缺口）。
    var hasCoverageGap: Bool {
        status != .granted
    }

    /// 当前权限状态对应的本地化状态文案 key。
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

    /// 未授权时透明列出的不可读覆盖范围缺口清单；绝不伪装成 100% 覆盖。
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

    /// 重新执行只读权限探测。
    func refresh() {
        status = probe.probeStatus()
    }

    /// 引导用户打开系统设置中的“完全磁盘访问权限”面板。
    func openSystemSettings() {
        guard let url = Self.systemSettingsPrivacyURL else {
            return
        }
        openURLHandler(url)
    }
}
