import SwiftUI

/// App 级主窗口启动视图：包装 `MainWindowView` 并挂载一次性续跑恢复任务。
struct SpaceGuardLaunchSceneView: View {
    @Bindable var shellState: AppShellState

    var body: some View {
        MainWindowView(shellState: shellState)
            .task {
                await shellState.performLaunchResumeIfNeeded()
            }
    }
}

/// SpaceGuard macOS 原生应用入口（主窗口 + 顶部菜单栏只读哨兵）。
@main
struct SpaceGuardApp: App {
    /// 主窗口 Scene 标识符。
    static let mainWindowID = "spaceguard-main-window"

    @NSApplicationDelegateAdaptor(VolumeTerminationDelegate.self) private var appDelegate
    private var shellState: AppShellState { appDelegate.shellState }

    var body: some Scene {
        WindowGroup(shellState.localization.text("app.name"), id: Self.mainWindowID) {
            SpaceGuardLaunchSceneView(shellState: shellState)
        }

        MenuBarExtra {
            MenuBarSentinelView(shellState: shellState)
                .task {
                    await shellState.performLaunchResumeIfNeeded()
                }
        } label: {
            MenuBarLabelView(shellState: shellState)
        }
        .menuBarExtraStyle(.window)
    }
}
