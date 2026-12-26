import AppKit
import Observation
import SpaceGuardUninstaller

/// 用户明确打开设置才安排一次只读复查。系统设置能打开不代表授权成功。
@MainActor
@Observable
final class UninstallAccessRecovery {
    private var pending: UninstallAccessDiagnosis?
    private(set) var failedToOpen = false
    private let openURL: (URL) -> Bool

    init(openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.openURL = openURL
    }

    func cancel() {
        pending = nil
        failedToOpen = false
    }

    func open(_ diagnosis: UninstallAccessDiagnosis) {
        cancel()
        guard let settings = diagnosis.settings else { return }
        // 只定位「隐私与安全性」；不同系统小版本的子项锚点不稳定，正文给出手动导航路径。
        let anchor = settings == .appManagement ? "?Privacy_AppBundles" : "?Privacy"
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security" + anchor),
              openURL(url) else {
            failedToOpen = true
            return
        }
        pending = diagnosis
    }

    @discardableResult
    func recheck(
        catalog: InstalledAppsListController,
        preview: SelectedLocalAppPreviewController,
        uninstall: SingleAppUninstallController,
        read: SelectedAppAutomaticPreview.Reader? = nil
    ) -> Task<Void, Never>? {
        guard let reason = pending else { return nil }
        pending = nil
        guard !uninstall.isSubmitting else { return nil }
        if let prompt = uninstall.prompt { uninstall.cancel(prompt) }
        // 移动结果未知时只重新列出安装项。保留失败提示，绝不发起新卸载。
        if reason == .readDenied(.cache), uninstall.outcome == nil,
           let selected = preview.snapshot, let info = preview.appInfo,
           preview.confirmedLocation == selected.path, preview.automatic?.cache == .readDenied {
            let app = AppLastUseInstallation(installation: selected.installation,
                                             displayName: info.name, path: selected.path)
            return preview.selectFromCatalog(app, preview: read)
        }
        return catalog.reload()
    }
}
