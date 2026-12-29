import AppKit

/// 主窗口与菜单栏共用同一份状态；负责真实 FDA 探测、自动悬浮权限引导及优雅退出清理。
@MainActor
final class VolumeTerminationDelegate: NSObject, NSApplicationDelegate {
    let shellState: AppShellState
    private var activationObserver: NSObjectProtocol?

    override convenience init() {
        self.init(shellState: AppShellState(fdaChecker: FDAChecker(probe: LiveSystemFDAProbe())))
    }

    init(shellState: AppShellState) {
        self.shellState = shellState
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyBundledAppIconIfNeeded()
        shellState.fdaChecker.refresh()
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.shellState.fdaChecker.refresh()
                self?.shellState.menuBarGovernance.accessibilityChecker.refresh()
            }
        }

        // 仅在非单元测试的真实运行态恢复本地持久化快照与续监，避免干扰无头单测。
        if !LocalStateStorageLayout.isRunningUnderUnitTests {
            shellState.burstRadar.restoreOnLaunchAndAutoResumeIfNeeded()
            shellState.spaceReclaim.restorePersistedStateIfAvailable()
            shellState.worktreeMonitor.restorePersistedSummaryAndStartPatrolIfNeeded()
            // 稍作延迟让 SwiftUI MenuBarExtra 哨兵先挂载，保证治理箭头紧挨着哨兵左侧出现
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                self?.shellState.menuBarGovernance.startIfNeeded()
            }
        }

        // 仅在真实 .app 启动且尚未获得完全磁盘访问权限时自动浮出置顶引导窗。
        guard Bundle.main.bundleURL.pathExtension == "app",
              shellState.fdaChecker.status != .granted else {
            return
        }
        Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard let self, self.shellState.fdaChecker.status != .granted else { return }
            self.shellState.presentFDAGuide(openSettingsImmediately: false)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        shellState.fdaGuideController.close()
        shellState.menuBarGovernance.prepareForTermination()
        shellState.burstRadar.prepareForApplicationTermination()
        shellState.spaceReclaim.flushPersistenceForTermination()
        shellState.worktreeMonitor.prepareForApplicationTermination()
        return .terminateNow
    }

    /// 优先将打包内置的 `AppIcon.icns` 应用为进程图标（兼容 `swift run` 开发态与 `.app` 正式态）。
    private func applyBundledAppIconIfNeeded() {
        if let iconURL = Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApp?.applicationIconImage = iconImage
        }
    }
}
