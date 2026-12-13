import SwiftUI

/// SpaceGuard macOS 原生应用入口（主窗口 + 顶部菜单栏只读哨兵）。
@main
struct SpaceGuardApp: App {
    /// 主窗口 Scene 标识符。
    static let mainWindowID = "spaceguard-main-window"

    @State private var shellState = AppShellState()

    var body: some Scene {
        WindowGroup(shellState.localization.text("app.name"), id: Self.mainWindowID) {
            MainWindowView(shellState: shellState)
                .task {
                    await shellState.performLaunchResumeIfNeeded()
                }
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
