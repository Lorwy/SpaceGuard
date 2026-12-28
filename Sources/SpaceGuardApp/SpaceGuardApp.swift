import AppKit
import SwiftUI

/// App 级主窗口启动视图：包装 `MainWindowView` 并在出现时同步外观偏好。
struct SpaceGuardLaunchSceneView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MainWindowView(shellState: shellState)
            .onAppear {
                shellState.applyCurrentAppearanceToApplication()
                shellState.openMainWindowHandler = {
                    SpaceGuardApp.focusOrOpenMainWindow(openWindow: openWindow)
                }
            }
    }
}

/// SpaceGuard macOS 原生应用入口（单实例主窗口 + 顶部菜单栏轻量面板）。
@main
struct SpaceGuardApp: App {
    /// 主窗口 Scene 标识符。
    static let mainWindowID = "spaceguard-main-window"

    @NSApplicationDelegateAdaptor(VolumeTerminationDelegate.self) private var appDelegate
    private var shellState: AppShellState { appDelegate.shellState }

    /// 优先唤醒并前置已经打开的主窗口；仅在主窗口未打开时才创建，绝不重复开启多窗口。
    @MainActor
    static func focusOrOpenMainWindow(openWindow: OpenWindowAction) {
        if focusExistingMainWindowIfPresent() {
            return
        }
        openWindow(id: Self.mainWindowID)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// 尝试前置已存在的主窗口；成功返回 `true`。
    @MainActor
    @discardableResult
    static func focusExistingMainWindowIfPresent() -> Bool {
        NSApplication.shared.activate(ignoringOtherApps: true)
        if let existing = existingMainWindow() {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            return true
        }
        return false
    }

    @MainActor
    private static func existingMainWindow() -> NSWindow? {
        NSApplication.shared.windows.first { window in
            guard !(window is NSPanel), window.canBecomeMain else { return false }
            let identifier = window.identifier?.rawValue ?? ""
            if identifier.contains(Self.mainWindowID) {
                return true
            }
            return window.isVisible || window.isMiniaturized
        }
    }

    var body: some Scene {
        Window(shellState.localization.text("app.name"), id: Self.mainWindowID) {
            SpaceGuardLaunchSceneView(shellState: shellState)
        }
        .defaultSize(
            width: MainWindowView.defaultWindowWidth,
            height: MainWindowView.defaultWindowHeight
        )
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarSentinelView(shellState: shellState)
                .preferredColorScheme(shellState.appearancePreference.colorScheme)
        } label: {
            MenuBarLabelView(shellState: shellState)
        }
        .menuBarExtraStyle(.window)
    }
}
